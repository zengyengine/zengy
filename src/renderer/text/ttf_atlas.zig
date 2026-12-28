//! Anti-aliased TrueType Font Atlas (`official.text`).
//!
//! Bakes an embedded TTF font (such as `FiraSans-Regular.ttf`) into an RGBA8
//! alpha-masked glyph atlas using `stb_truetype` with proportional advances. Layout walks Unicode code points
//! independently for glyph lookup. Layout clusters graphemes, shapes the Arabic letters in `clusters.zig`,
//! composes the ZWJ family sequence when the font bakes that composed glyph, and reorders right-to-left runs.
//! Kerning and a full shaping library stay with an optional `LayoutProvider`.

const std = @import("std");
const graphics = @import("graphics");
const text_pkg = @import("text.zig");
const var_font = @import("var_font.zig");

const ZengyBakedChar = extern struct {
    x0: u16,
    y0: u16,
    x1: u16,
    y1: u16,
    xoff: f32,
    yoff: f32,
    xadvance: f32,
};

extern fn zengy_ttf_bake(
    ttf_data: [*]const u8,
    pixel_height: f32,
    out_alpha: [*]u8,
    pw: c_int,
    ph: c_int,
    out_chars: [*]ZengyBakedChar,
    out_ascent: *f32,
) c_int;

extern fn zengy_ttf_bake_codepoints(
    ttf_data: [*]const u8,
    pixel_height: f32,
    out_alpha: [*]u8,
    pw: c_int,
    ph: c_int,
    codepoints: [*]const c_int,
    count: c_int,
    out_chars: [*]ZengyBakedChar,
) c_int;

extern fn zengy_ttf_bake_extra(
    ttf_data: [*]const u8,
    pixel_height: f32,
    out_alpha: [*]u8,
    pw: c_int,
    ph: c_int,
    start_y: c_int,
    codepoints: [*]const c_int,
    count: c_int,
    out_chars: [*]ZengyBakedChar,
) c_int;

/// Code points baked beyond ASCII, sorted ascending: Latin-1 Supplement, Latin Extended-A,
/// common punctuation and currency, Greek, and Cyrillic. Code points the font lacks fall back to `?`.
pub const extra_codepoints: [extra_count]c_int = blk: {
    @setEvalBranchQuota(10_000);
    var out: [extra_count]c_int = undefined;
    var n: usize = 0;
    // Ascending ranges only: `glyph` binary-searches this table.
    for (0xA0..0x180) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for (0x391..0x3CA) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for (0x400..0x460) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for ([_]c_int{ 0x2013, 0x2014, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2026, 0x20AC, 0x2122 }) |c| {
        out[n] = c;
        n += 1;
    }
    std.debug.assert(n == extra_count);
    for (1..n) |i| std.debug.assert(out[i - 1] < out[i]);
    break :blk out;
};
const extra_count: usize = (0x180 - 0xA0) + 10 + (0x3CA - 0x391) + (0x460 - 0x400);

/// Code points baked for international text: combining marks, Arabic and Arabic presentation forms,
/// Devanagari, the zero-width joiner, the composed family glyph, and the emoji used by the composed-emoji check.
/// A font that lacks a code point leaves that slot empty, and `glyph` falls back to `?`.
pub const unicode_codepoints: [unicode_count]c_int = blk: {
    @setEvalBranchQuota(20_000);
    var out: [unicode_count]c_int = undefined;
    var n: usize = 0;
    for (0x0300..0x0370) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for (0x0600..0x0700) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for (0x0900..0x0980) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    out[n] = 0x200D;
    n += 1;
    // Private-use glyph the unicode fixture uses for 👨‍👩👧. Sorted with the other international code points.
    out[n] = composed_family_codepoint;
    n += 1;
    for (0xFE70..0xFF00) |c| {
        out[n] = @intCast(c);
        n += 1;
    }
    for ([_]c_int{ 0x1F467, 0x1F468, 0x1F469, 0x1F600 }) |c| {
        out[n] = c;
        n += 1;
    }
    std.debug.assert(n == unicode_count);
    for (1..n) |i| std.debug.assert(out[i - 1] < out[i]);
    break :blk out;
};
const unicode_count: usize = (0x0370 - 0x0300) + (0x0700 - 0x0600) + (0x0980 - 0x0900) + 2 + (0xFF00 - 0xFE70) + 4;

/// UTF-8 ZWJ family the audit draws as one composed emoji.
pub const family_sequence = "👨\u{200D}👩\u{200D}👧";
/// Code point baked for `family_sequence` when the font contains that composed glyph.
pub const composed_family_codepoint: u21 = 0xE000;

/// Embedded Fira Sans Regular TTF bytes (SIL Open Font License 1.1).
pub const FIRA_SANS_REGULAR: []const u8 = @embedFile("assets/fonts/FiraSans-Regular.ttf");

/// Outline fixture with Arabic, Arabic presentation forms, Devanagari, a combining mark, emoji,
/// and the composed family glyph at `composed_family_codepoint`.
/// The in-tree baker draws these code points from this font. `FIRA_SANS_REGULAR` does not contain them.
/// A consumer selects this font with `Renderer2D.registerFont` and a non-zero `font_id`. Font 0 stays Fira Sans.
pub const UNICODE_FIXTURE: []const u8 = @embedFile("assets/fonts/ZengyUnicodeFixture.ttf");

/// Embedded official Lucide Icons TTF bytes (ISC License).
pub const LUCIDE_TTF: []const u8 = @embedFile("assets/fonts/lucide.ttf");

/// Line pitch as a multiple of the text height, shared by measurement and drawing.
const line_spacing: f32 = 1.25;

/// One OpenType variation axis. Values are in the font's user units.
pub const FontAxis = struct {
    tag: [4]u8,
    value: f32,
};

/// Identity of a bake. Default axes match `bake`. A font with `fvar` and `gvar` changes the bitmap
/// when an axis value differs from the default instance.
pub fn variationCacheKey(ttf_bytes: []const u8, baked_px_h: f32, axes: []const FontAxis) u64 {
    var hasher = std.hash.Wyhash.init(0x747466);
    hasher.update(ttf_bytes);
    hasher.update(std.mem.asBytes(&baked_px_h));
    for (axes) |axis| {
        hasher.update(&axis.tag);
        hasher.update(std.mem.asBytes(&axis.value));
    }
    return hasher.final();
}

/// One laid-out TrueType glyph. Measure, draw, and cursor all read this record.
pub const TtfLayoutGlyph = struct {
    codepoint: u21,
    byte_index: usize,
    x: f32,
    y: f32,
    advance: f32,
    cluster: usize = 0,
};

/// One grapheme in the TrueType layout. Cursor stops only on these boundaries.
pub const TtfLayoutCluster = struct {
    byte_start: usize,
    byte_end: usize,
    x: f32,
    y: f32,
    advance: f32,
};

/// Shared TrueType layout. Glyphs stay one per code point. Cursor and selection follow graphemes.
/// Arabic letters use presentation forms when the neighbors join. Right-to-left runs are reordered.
pub const TtfLayout = struct {
    glyphs: []TtfLayoutGlyph,
    clusters: []TtfLayoutCluster = &.{},
    size: text_pkg.TextSize,
    target_px_h: f32,

    pub fn deinit(self: *TtfLayout, allocator: std.mem.Allocator) void {
        allocator.free(self.glyphs);
        if (self.clusters.len > 0) allocator.free(self.clusters);
        self.* = undefined;
    }

    /// Byte index of the caret nearest `x` on the line nearest `y`. The result is a grapheme boundary.
    pub fn cursorAt(self: *const TtfLayout, x: f32, y: f32) usize {
        if (self.clusters.len == 0) return 0;
        const line_h = self.target_px_h * line_spacing;
        var best = self.clusters[0].byte_start;
        var best_dist: f32 = std.math.inf(f32);
        for (self.clusters) |cluster| {
            const mid_y = cluster.y + line_h * 0.5;
            const dist = @abs(y - mid_y) * 1000.0 + @abs(x - cluster.x);
            if (dist < best_dist) {
                best_dist = dist;
                best = if (x > cluster.x + cluster.advance * 0.5) cluster.byte_end else cluster.byte_start;
            }
        }
        return best;
    }
};

/// Baked proportional TTF glyph atlas for ASCII 32..126.
pub const TtfAtlas = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    baked_px_h: f32,
    ascent_px: f32,
    chars: [95]ZengyBakedChar,
    /// Glyphs for `extra_codepoints` (same order); `xadvance < 0` marks a missing glyph.
    extra: [extra_count]ZengyBakedChar,
    /// Glyphs for `unicode_codepoints` (same order); `xadvance < 0` marks a missing glyph.
    unicode: [unicode_count]ZengyBakedChar,
    rgba_pixels: []u8,
    /// Variation axes recorded with this bake. Empty is the default instance.
    /// When the font contains the requested axes, the baked glyphs follow those values.
    axes: []const FontAxis = &.{},

    /// Returns the glyph drawn for `cp`: the baked glyph, or `?` when the code point is not in the
    /// atlas (outside ASCII, the extra ranges, and the international ranges, missing from the font,
    /// or out of atlas space).
    pub fn glyph(self: *const TtfAtlas, cp: u21) *const ZengyBakedChar {
        if (cp >= 32 and cp <= 126) return &self.chars[cp - 32];
        const key: c_int = @intCast(cp);
        const order = struct {
            fn cmp(k: c_int, item: c_int) std.math.Order {
                return std.math.order(k, item);
            }
        }.cmp;
        if (std.sort.binarySearch(c_int, &extra_codepoints, key, order)) |i| {
            if (self.extra[i].xadvance >= 0) return &self.extra[i];
        }
        if (std.sort.binarySearch(c_int, &unicode_codepoints, key, order)) |i| {
            if (self.unicode[i].xadvance >= 0) return &self.unicode[i];
        }
        return &self.chars['?' - 32];
    }

    /// True when `cp` baked a glyph from this font. A missing code point falls back to `?`.
    pub fn hasGlyph(self: *const TtfAtlas, cp: u21) bool {
        const drawn = self.glyph(cp);
        const missing = &self.chars['?' - 32];
        return drawn.xadvance >= 0 and (drawn.x0 != missing.x0 or drawn.y0 != missing.y0 or drawn.x1 != missing.x1 or drawn.y1 != missing.y1 or cp == '?');
    }

    /// Bakes the instance selected by `axes`. A font without `fvar`/`gvar`, or a request that
    /// matches the default instance, returns the same bitmap as `bake`.
    pub fn bakeWithAxes(allocator: std.mem.Allocator, ttf_bytes: []const u8, baked_px_h: f32, axes: []const FontAxis) !TtfAtlas {
        if (axes.len == 0 or !var_font.hasVariation(ttf_bytes)) {
            var atlas = try bake(allocator, ttf_bytes, baked_px_h);
            atlas.axes = axes;
            return atlas;
        }
        const requested = try allocator.alloc(var_font.AxisValue, axes.len);
        defer allocator.free(requested);
        for (axes, 0..) |axis, i| requested[i] = .{ .tag = axis.tag, .value = axis.value };
        const coords = try var_font.normalizedCoords(allocator, ttf_bytes, requested);
        defer allocator.free(coords);
        var any = false;
        for (coords) |coord| if (coord != 0) {
            any = true;
            break;
        };
        if (!any) {
            var atlas = try bake(allocator, ttf_bytes, baked_px_h);
            atlas.axes = axes;
            return atlas;
        }
        var atlas = try bakeVaried(allocator, ttf_bytes, baked_px_h, coords);
        atlas.axes = axes;
        return atlas;
    }

    /// Bakes `ttf_bytes` at `baked_px_h` into a `1024x1024` white RGBA8 texture (ASCII on top,
    /// extended glyphs below).
    pub fn bake(allocator: std.mem.Allocator, ttf_bytes: []const u8, baked_px_h: f32) !TtfAtlas {
        const w: u32 = 1024;
        const h: u32 = 1024;
        const alpha_buf = try allocator.alloc(u8, w * h);
        defer allocator.free(alpha_buf);
        @memset(alpha_buf, 0);

        var chars: [95]ZengyBakedChar = undefined;
        var ascent_px: f32 = baked_px_h * 0.8;
        if (zengy_ttf_bake(
            ttf_bytes.ptr,
            baked_px_h,
            alpha_buf.ptr,
            @intCast(w),
            @intCast(h),
            &chars,
            &ascent_px,
        ) == 0) {
            return error.FontBakeFailed;
        }

        // The extended glyphs go below the last row used by the ASCII bake.
        var ascii_bottom: u32 = 0;
        for (chars) |c| ascii_bottom = @max(ascii_bottom, c.y1);
        var extra: [extra_count]ZengyBakedChar = undefined;
        _ = zengy_ttf_bake_extra(
            ttf_bytes.ptr,
            baked_px_h,
            alpha_buf.ptr,
            @intCast(w),
            @intCast(h),
            @intCast(ascii_bottom + 3),
            &extra_codepoints,
            @intCast(extra_count),
            &extra,
        );

        var unicode_bottom: u32 = ascii_bottom;
        for (extra) |c| unicode_bottom = @max(unicode_bottom, c.y1);
        var unicode: [unicode_count]ZengyBakedChar = undefined;
        _ = zengy_ttf_bake_extra(
            ttf_bytes.ptr,
            baked_px_h,
            alpha_buf.ptr,
            @intCast(w),
            @intCast(h),
            @intCast(unicode_bottom + 3),
            &unicode_codepoints,
            @intCast(unicode_count),
            &unicode,
        );

        const rgba = try allocator.alloc(u8, w * h * 4);
        for (alpha_buf, 0..) |a, i| {
            const base = i * 4;
            rgba[base] = 255;
            rgba[base + 1] = 255;
            rgba[base + 2] = 255;
            rgba[base + 3] = a;
        }

        return .{
            .allocator = allocator,
            .width = w,
            .height = h,
            .baked_px_h = baked_px_h,
            .ascent_px = ascent_px,
            .chars = chars,
            .extra = extra,
            .unicode = unicode,
            .rgba_pixels = rgba,
        };
    }

    const ShapeVertex = extern struct {
        x: i16,
        y: i16,
        cx: i16,
        cy: i16,
        cx1: i16,
        cy1: i16,
        kind: u8,
        padding: u8 = 0,
    };

    extern fn zengy_ttf_raster_shape(
        verts: [*]const ShapeVertex,
        n: c_int,
        scale: f32,
        out: ?[*]u8,
        out_cap: c_int,
        gw: *c_int,
        gh: *c_int,
        xoff: *c_int,
        yoff: *c_int,
    ) c_int;

    fn shapeFromOutline(allocator: std.mem.Allocator, outline: var_font.Outline) ![]ShapeVertex {
        var verts: std.ArrayList(ShapeVertex) = .empty;
        errdefer verts.deinit(allocator);
        var start: usize = 0;
        for (outline.ends) |end| {
            const last: usize = end;
            if (last < start or last >= outline.points.len) break;
            const count = last - start + 1;
            var first_on: ?usize = null;
            var i: usize = 0;
            while (i < count) : (i += 1) {
                if (outline.points[start + i].on_curve) {
                    first_on = i;
                    break;
                }
            }
            const origin = first_on orelse 0;
            const first = outline.points[start + origin];
            try verts.append(allocator, .{ .x = clampFont(first.x), .y = clampFont(first.y), .cx = 0, .cy = 0, .cx1 = 0, .cy1 = 0, .kind = 1 });
            var step: usize = 1;
            while (step <= count) : (step += 1) {
                const idx = start + (origin + step) % count;
                const point = outline.points[idx];
                if (point.on_curve) {
                    if (step == count) break;
                    try verts.append(allocator, .{ .x = clampFont(point.x), .y = clampFont(point.y), .cx = 0, .cy = 0, .cx1 = 0, .cy1 = 0, .kind = 2 });
                } else {
                    const next_i = start + (origin + step + 1) % count;
                    const next = outline.points[next_i];
                    const end_x = if (next.on_curve) next.x else (point.x + next.x) * 0.5;
                    const end_y = if (next.on_curve) next.y else (point.y + next.y) * 0.5;
                    try verts.append(allocator, .{
                        .x = clampFont(end_x),
                        .y = clampFont(end_y),
                        .cx = clampFont(point.x),
                        .cy = clampFont(point.y),
                        .cx1 = 0,
                        .cy1 = 0,
                        .kind = 3,
                    });
                    if (next.on_curve) step += 1;
                    if (step >= count) break;
                }
            }
            start = last + 1;
        }
        return verts.toOwnedSlice(allocator);
    }

    fn clampFont(value: f32) i16 {
        const rounded = @round(value);
        if (rounded > 32767) return 32767;
        if (rounded < -32768) return -32768;
        return @intFromFloat(rounded);
    }

    fn bakeVaried(allocator: std.mem.Allocator, ttf_bytes: []const u8, baked_px_h: f32, coords: []const f32) !TtfAtlas {
        const w: u32 = 1024;
        const h: u32 = 1024;
        const alpha_buf = try allocator.alloc(u8, w * h);
        defer allocator.free(alpha_buf);
        @memset(alpha_buf, 0);
        const ascent = try var_font.ascender(ttf_bytes);
        const descent = try var_font.descender(ttf_bytes);
        const scale = baked_px_h / @as(f32, @floatFromInt(ascent - descent));
        var chars: [95]ZengyBakedChar = undefined;
        var extra: [extra_count]ZengyBakedChar = undefined;
        var unicode: [unicode_count]ZengyBakedChar = undefined;
        var pen_x: u32 = 1;
        var pen_y: u32 = 1;
        var row_h: u32 = 0;
        for (0..95) |i| {
            chars[i] = try bakeVariedGlyph(allocator, ttf_bytes, coords, @intCast(32 + i), scale, alpha_buf, w, h, &pen_x, &pen_y, &row_h, false);
        }
        for (extra_codepoints, 0..) |cp, i| {
            extra[i] = try bakeVariedGlyph(allocator, ttf_bytes, coords, cp, scale, alpha_buf, w, h, &pen_x, &pen_y, &row_h, true);
        }
        for (unicode_codepoints, 0..) |cp, i| {
            unicode[i] = try bakeVariedGlyph(allocator, ttf_bytes, coords, cp, scale, alpha_buf, w, h, &pen_x, &pen_y, &row_h, true);
        }
        const rgba = try allocator.alloc(u8, w * h * 4);
        for (alpha_buf, 0..) |a, i| {
            const base = i * 4;
            rgba[base] = 255;
            rgba[base + 1] = 255;
            rgba[base + 2] = 255;
            rgba[base + 3] = a;
        }
        return .{
            .allocator = allocator,
            .width = w,
            .height = h,
            .baked_px_h = baked_px_h,
            .ascent_px = @as(f32, @floatFromInt(ascent)) * scale,
            .chars = chars,
            .extra = extra,
            .unicode = unicode,
            .rgba_pixels = rgba,
        };
    }

    fn bakeVariedGlyph(
        allocator: std.mem.Allocator,
        ttf_bytes: []const u8,
        coords: []const f32,
        codepoint: c_int,
        scale: f32,
        alpha_buf: []u8,
        atlas_w: u32,
        atlas_h: u32,
        pen_x: *u32,
        pen_y: *u32,
        row_h: *u32,
        missing_negative: bool,
    ) !ZengyBakedChar {
        const glyph_id = try var_font.glyphIndex(ttf_bytes, @intCast(codepoint));
        if (glyph_id == 0 and missing_negative) {
            return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .xoff = 0, .yoff = 0, .xadvance = -1 };
        }
        var outline = try var_font.outlineForGlyph(allocator, ttf_bytes, glyph_id, coords);
        defer outline.deinit(allocator);
        const verts = try shapeFromOutline(allocator, outline);
        defer allocator.free(verts);
        var gw: c_int = 0;
        var gh: c_int = 0;
        var xoff: c_int = 0;
        var yoff: c_int = 0;
        if (verts.len == 0 or zengy_ttf_raster_shape(verts.ptr, @intCast(verts.len), scale, null, 0, &gw, &gh, &xoff, &yoff) == 0) {
            return .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0, .xoff = 0, .yoff = 0, .xadvance = outline.advance * scale };
        }
        const scratch = try allocator.alloc(u8, @intCast(gw * gh));
        defer allocator.free(scratch);
        _ = zengy_ttf_raster_shape(verts.ptr, @intCast(verts.len), scale, scratch.ptr, gw * gh, &gw, &gh, &xoff, &yoff);
        const tw: u32 = @intCast(@max(gw, 0));
        const th: u32 = @intCast(@max(gh, 0));
        if (pen_x.* + tw + 2 > atlas_w) {
            pen_x.* = 1;
            pen_y.* += row_h.* + 2;
            row_h.* = 0;
        }
        if (pen_y.* + th + 2 > atlas_h) return error.FontBakeFailed;
        var row: u32 = 0;
        while (row < th) : (row += 1) {
            const dst = (pen_y.* + row) * atlas_w + pen_x.*;
            const src = row * tw;
            @memcpy(alpha_buf[dst .. dst + tw], scratch[src .. src + tw]);
        }
        const placed = ZengyBakedChar{
            .x0 = @intCast(pen_x.*),
            .y0 = @intCast(pen_y.*),
            .x1 = @intCast(pen_x.* + tw),
            .y1 = @intCast(pen_y.* + th),
            .xoff = @floatFromInt(xoff),
            .yoff = @floatFromInt(yoff),
            .xadvance = outline.advance * scale,
        };
        pen_x.* += tw + 2;
        if (th > row_h.*) row_h.* = th;
        return placed;
    }

    /// Frees the baked RGBA8 pixel buffer.
    pub fn deinit(self: *TtfAtlas) void {
        self.allocator.free(self.rgba_pixels);
    }

    /// Builds the TrueType layout shared by measure, draw, and cursor.
    pub fn layoutText(self: *const TtfAtlas, allocator: std.mem.Allocator, text: []const u8, target_px_h: f32) !TtfLayout {
        const clusters = text_pkg.clusters;
        const s = target_px_h / self.baked_px_h;
        var glyphs: std.ArrayList(TtfLayoutGlyph) = .empty;
        errdefer glyphs.deinit(allocator);
        var cluster_list: std.ArrayList(TtfLayoutCluster) = .empty;
        errdefer cluster_list.deinit(allocator);
        var max_w: f32 = 0;
        var pen_x: f32 = 0;
        var line: f32 = 0;
        var line_start: usize = 0;
        var i: usize = 0;
        while (i < text.len) {
            const cluster_end = clusters.nextGrapheme(text, i);
            var scan = i;
            const first = text_pkg.nextCodepoint(text, &scan);
            if (first == '\n' or first == '\r') {
                try reorderTtfLine(allocator, glyphs.items, cluster_list.items, line_start);
                if (pen_x > max_w) max_w = pen_x;
                pen_x = 0;
                line += 1;
                i = cluster_end;
                line_start = cluster_list.items.len;
                continue;
            }
            const cluster_index = cluster_list.items.len;
            const cluster_x = pen_x;
            var cluster_advance: f32 = 0;
            if (std.mem.eql(u8, text[i..cluster_end], family_sequence) and self.hasGlyph(composed_family_codepoint)) {
                const advance = self.glyph(composed_family_codepoint).xadvance * s;
                const y = line * target_px_h * line_spacing;
                try glyphs.append(allocator, .{
                    .codepoint = composed_family_codepoint,
                    .byte_index = i,
                    .x = cluster_x,
                    .y = y,
                    .advance = advance,
                    .cluster = cluster_index,
                });
                try cluster_list.append(allocator, .{
                    .byte_start = i,
                    .byte_end = cluster_end,
                    .x = cluster_x,
                    .y = y,
                    .advance = advance,
                });
                pen_x += advance;
                i = cluster_end;
                continue;
            }
            var prev_letter: ?u21 = null;
            if (i > 0) {
                var back = clusters.prevGrapheme(text, i);
                while (back < i) {
                    const cp = text_pkg.nextCodepoint(text, &back);
                    if (!clusters.extendsGrapheme(cp)) prev_letter = cp;
                }
            }
            var cursor = i;
            const y = line * target_px_h * line_spacing;
            while (cursor < cluster_end) {
                const start = cursor;
                const raw = text_pkg.nextCodepoint(text, &cursor);
                var next_letter: ?u21 = null;
                var look = cursor;
                while (look < text.len) {
                    const cp = text_pkg.nextCodepoint(text, &look);
                    if (cp == '\n' or cp == '\r') break;
                    if (!clusters.extendsGrapheme(cp)) {
                        next_letter = cp;
                        break;
                    }
                }
                const cp = clusters.shapeArabic(prev_letter, raw, next_letter);
                if (!clusters.extendsGrapheme(raw)) prev_letter = raw;
                const advance: f32 = if (start != i and clusters.extendsGrapheme(raw)) 0 else self.glyph(cp).xadvance * s;
                try glyphs.append(allocator, .{
                    .codepoint = cp,
                    .byte_index = start,
                    .x = cluster_x + cluster_advance,
                    .y = y,
                    .advance = advance,
                    .cluster = cluster_index,
                });
                cluster_advance += advance;
            }
            try cluster_list.append(allocator, .{
                .byte_start = i,
                .byte_end = cluster_end,
                .x = cluster_x,
                .y = y,
                .advance = cluster_advance,
            });
            pen_x += cluster_advance;
            i = cluster_end;
        }
        try reorderTtfLine(allocator, glyphs.items, cluster_list.items, line_start);
        if (pen_x > max_w) max_w = pen_x;
        const lines = line + 1;
        return .{
            .glyphs = try glyphs.toOwnedSlice(allocator),
            .clusters = try cluster_list.toOwnedSlice(allocator),
            .size = .{ .width = max_w, .height = target_px_h + (lines - 1) * target_px_h * line_spacing },
            .target_px_h = target_px_h,
        };
    }

    /// Measures proportional text bounding box at `target_px_h`.
    pub fn measureText(self: *const TtfAtlas, text: []const u8, target_px_h: f32) text_pkg.TextSize {
        var layout = self.layoutText(std.heap.page_allocator, text, target_px_h) catch return .{ .width = 0, .height = target_px_h };
        defer layout.deinit(std.heap.page_allocator);
        return layout.size;
    }

    /// Emits proportional textured quads for `text` at target pixel height `target_px_h`.
    pub fn emitTextQuads(
        self: *const TtfAtlas,
        allocator: std.mem.Allocator,
        out_quads: *std.ArrayList(text_pkg.TextQuad),
        x: f32,
        y: f32,
        text: []const u8,
        target_px_h: f32,
        color: graphics.Color,
    ) !void {
        const s = target_px_h / self.baked_px_h;
        const baseline = y + self.ascent_px * s;
        const aw: f32 = @floatFromInt(self.width);
        const ah: f32 = @floatFromInt(self.height);
        var layout = try self.layoutText(allocator, text, target_px_h);
        defer layout.deinit(allocator);
        for (layout.glyphs) |placed| {
            if (placed.codepoint == ' ') continue;
            const bc = self.glyph(placed.codepoint).*;
            const gw = @as(f32, @floatFromInt(bc.x1 - bc.x0)) * s;
            const gh = @as(f32, @floatFromInt(bc.y1 - bc.y0)) * s;
            if (gw > 0 and gh > 0) {
                try out_quads.append(allocator, .{
                    .x = x + placed.x + bc.xoff * s,
                    .y = baseline + placed.y + bc.yoff * s,
                    .width = gw,
                    .height = gh,
                    .u0 = @as(f32, @floatFromInt(bc.x0)) / aw,
                    .v0 = @as(f32, @floatFromInt(bc.y0)) / ah,
                    .u1 = @as(f32, @floatFromInt(bc.x1)) / aw,
                    .v1 = @as(f32, @floatFromInt(bc.y1)) / ah,
                    .color = color,
                });
            }
        }
    }

    /// Byte index of the caret nearest `(x, y)` for text laid out like `measureText` and `emitTextQuads`.
    pub fn cursorAt(self: *const TtfAtlas, text: []const u8, target_px_h: f32, x: f32, y: f32) usize {
        var layout = self.layoutText(std.heap.page_allocator, text, target_px_h) catch return 0;
        defer layout.deinit(std.heap.page_allocator);
        return layout.cursorAt(x, y);
    }
};

fn reorderTtfLine(allocator: std.mem.Allocator, glyphs: []TtfLayoutGlyph, all_clusters: []TtfLayoutCluster, line_start: usize) !void {
    const line_clusters = all_clusters[line_start..];
    if (line_clusters.len == 0) return;
    const codepoints = try allocator.alloc(u21, line_clusters.len);
    defer allocator.free(codepoints);
    for (line_clusters, 0..) |cluster, index| {
        codepoints[index] = 0xFFFD;
        for (glyphs) |glyph| {
            if (glyph.byte_index == cluster.byte_start) {
                codepoints[index] = glyph.codepoint;
                break;
            }
        }
    }
    const order = try text_pkg.clusters.visualOrder(allocator, codepoints, .auto);
    defer allocator.free(order);
    var unchanged = true;
    for (order, 0..) |src, dst| if (src != dst) {
        unchanged = false;
        break;
    };
    if (unchanged) return;
    var x: f32 = 0;
    for (order) |logical| {
        const cluster_index = line_start + logical;
        const cluster = &all_clusters[cluster_index];
        const dx = x - cluster.x;
        cluster.x = x;
        for (glyphs) |*glyph| {
            if (glyph.cluster == cluster_index) glyph.x += dx;
        }
        x += cluster.advance;
    }
}

/// Official Lucide icon codepoints matching `graphics.IconKind` order.
pub const LUCIDE_ICON_CODEPOINTS = [_]c_int{
    0xe06c, // check
    0xe06d, // chevron_down
    0xe06e, // chevron_left
    0xe06f, // chevron_right
    0xe070, // chevron_up
    0xe1b2, // close_x
    0xe0eb, // grip_vertical
    0xe1dd, // color_wheel (palette)
    0xe13d, // plus
    0xe11c, // minus
    0xe151, // search
    0xe154, // settings
    0xe0ba, // eye
    0xe0bb, // eye_off
    0xe0b4, // droplet
    0xe59c, // opacity (blend)
    0xe257, // corner_radius (scan)
    0xe113, // maximize_2
    0xe0ff, // grid_2x2 (layout-grid)
    0xe29a, // sliders_horizontal
    0xe185, // align_left
    0xe182, // align_center
    0xe183, // align_right
    0xe184, // align_justify
    0xe45b, // align_top (arrow-up-to-line)
    0xe43c, // align_middle (fold-vertical)
    0xe455, // align_bottom (arrow-down-to-line)
    0xe19a, // underline
    0xe177, // strikethrough
    0xe106, // list_bullet
    0xe1d1, // list_ordered
    0xe18e, // trash_2
    0xe09e, // copy
    0xe0d7, // folder
    0xe0c0, // file
    0xe13c, // play
    0xe12e, // pause
    0xe145, // refresh_cw
    0xe082, // help_circle
    0xe0f9, // info
    0xe193, // alert_triangle
    0xe226, // check_circle
};

/// Baked anti-aliased Lucide icon atlas.
pub const IconAtlas = struct {
    allocator: std.mem.Allocator,
    width: u32,
    height: u32,
    baked_px_h: f32,
    chars: [LUCIDE_ICON_CODEPOINTS.len]ZengyBakedChar,
    rgba_pixels: []u8,

    /// Bakes `LUCIDE_TTF` for all `LUCIDE_ICON_CODEPOINTS` into a `512x512` RGBA8 texture.
    pub fn bake(allocator: std.mem.Allocator, baked_px_h: f32) !IconAtlas {
        const w: u32 = 512;
        const h: u32 = 512;
        const alpha = try allocator.alloc(u8, w * h);
        defer allocator.free(alpha);
        @memset(alpha, 0);

        var chars: [LUCIDE_ICON_CODEPOINTS.len]ZengyBakedChar = undefined;
        const ok = zengy_ttf_bake_codepoints(
            LUCIDE_TTF.ptr,
            baked_px_h,
            alpha.ptr,
            @intCast(w),
            @intCast(h),
            &LUCIDE_ICON_CODEPOINTS,
            @intCast(LUCIDE_ICON_CODEPOINTS.len),
            &chars,
        );
        if (ok == 0) return error.TtfBakeFailed;

        const rgba = try allocator.alloc(u8, w * h * 4);
        for (alpha, 0..) |a, i| {
            rgba[i * 4 + 0] = 255;
            rgba[i * 4 + 1] = 255;
            rgba[i * 4 + 2] = 255;
            rgba[i * 4 + 3] = a;
        }
        return .{
            .allocator = allocator,
            .width = w,
            .height = h,
            .baked_px_h = baked_px_h,
            .chars = chars,
            .rgba_pixels = rgba,
        };
    }

    /// Releases the baked icon atlas pixel buffer.
    pub fn deinit(self: *IconAtlas) void {
        self.allocator.free(self.rgba_pixels);
    }

    /// Returns a `TextQuad` for icon `kind_idx` centered inside `(x, y, size, size)`.
    pub fn makeIconQuad(self: *const IconAtlas, kind_idx: usize, x: f32, y: f32, size: f32, color: graphics.Color) ?text_pkg.TextQuad {
        if (kind_idx >= self.chars.len) return null;
        const bc = self.chars[kind_idx];
        const gw: f32 = @floatFromInt(bc.x1 - bc.x0);
        const gh: f32 = @floatFromInt(bc.y1 - bc.y0);
        if (gw <= 0.0 or gh <= 0.0) return null;
        const s = size / self.baked_px_h;
        const qw = gw * s;
        const qh = gh * s;
        const aw: f32 = @floatFromInt(self.width);
        const ah: f32 = @floatFromInt(self.height);
        return .{
            .x = @round(x + (size - qw) * 0.5),
            .y = @round(y + (size - qh) * 0.5),
            .width = qw,
            .height = qh,
            .u0 = @as(f32, @floatFromInt(bc.x0)) / aw,
            .v0 = @as(f32, @floatFromInt(bc.y0)) / ah,
            .u1 = @as(f32, @floatFromInt(bc.x1)) / aw,
            .v1 = @as(f32, @floatFromInt(bc.y1)) / ah,
            .color = color,
        };
    }
};
