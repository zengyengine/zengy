//! Embedded Bitmap Font Atlas & Text Measurement Package (`official.text`).
//!
//! Provides a zero-dependency 8x8 ASCII (32..126) bitmap font atlas, glyph UV lookup,
//! text measurement, and quad emission for GPU text rendering without requiring
//! external font files or `SDL3_ttf` DLLs.

const std = @import("std");
const graphics = @import("graphics");
pub const ttf_atlas = @import("ttf_atlas.zig");
pub const clusters = @import("clusters.zig");
pub const TtfAtlas = ttf_atlas.TtfAtlas;
pub const IconAtlas = ttf_atlas.IconAtlas;
pub const FIRA_SANS_REGULAR = ttf_atlas.FIRA_SANS_REGULAR;
pub const UNICODE_FIXTURE = ttf_atlas.UNICODE_FIXTURE;

pub const GLYPH_W: u32 = 8;
pub const GLYPH_H: u32 = 8;
pub const ATLAS_COLS: u32 = 16;
pub const ATLAS_ROWS: u32 = 6;
pub const ATLAS_WIDTH: u32 = ATLAS_COLS * GLYPH_W; // 128
pub const ATLAS_HEIGHT: u32 = ATLAS_ROWS * GLYPH_H; // 48

pub const TextSize = struct {
    width: f32,
    height: f32,
};

pub const UvRect = struct {
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
};

pub const TextQuad = struct {
    x: f32,
    y: f32,
    width: f32,
    height: f32,
    u0: f32,
    v0: f32,
    u1: f32,
    v1: f32,
    color: graphics.Color,
};

/// 8x8 monochrome bitmap font for ASCII 32..126 (each byte is 1 row, MSB = leftmost pixel).
pub const FONT_8X8: [95][8]u8 = .{
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, // 32 ' '
    .{ 0x18, 0x18, 0x18, 0x18, 0x18, 0x00, 0x18, 0x00 }, // 33 '!'
    .{ 0x6C, 0x6C, 0x24, 0x00, 0x00, 0x00, 0x00, 0x00 }, // 34 '"'
    .{ 0x6C, 0x6C, 0xFE, 0x6C, 0xFE, 0x6C, 0x6C, 0x00 }, // 35 '#'
    .{ 0x18, 0x3E, 0x60, 0x3C, 0x06, 0x7C, 0x18, 0x00 }, // 36 '$'
    .{ 0x00, 0xC6, 0xCC, 0x18, 0x30, 0x66, 0xC6, 0x00 }, // 37 '%'
    .{ 0x38, 0x6C, 0x38, 0x76, 0xDC, 0xCC, 0x76, 0x00 }, // 38 '&'
    .{ 0x18, 0x18, 0x30, 0x00, 0x00, 0x00, 0x00, 0x00 }, // 39 '\''
    .{ 0x0C, 0x18, 0x30, 0x30, 0x30, 0x18, 0x0C, 0x00 }, // 40 '('
    .{ 0x30, 0x18, 0x0C, 0x0C, 0x0C, 0x18, 0x30, 0x00 }, // 41 ')'
    .{ 0x00, 0x66, 0x3C, 0xFF, 0x3C, 0x66, 0x00, 0x00 }, // 42 '*'
    .{ 0x00, 0x18, 0x18, 0x7E, 0x18, 0x18, 0x00, 0x00 }, // 43 '+'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x30 }, // 44 ','
    .{ 0x00, 0x00, 0x00, 0x7E, 0x00, 0x00, 0x00, 0x00 }, // 45 '-'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x18, 0x18, 0x00 }, // 46 '.'
    .{ 0x06, 0x0C, 0x18, 0x30, 0x60, 0xC0, 0x80, 0x00 }, // 47 '/'
    .{ 0x7C, 0xC6, 0xCE, 0xD6, 0xE6, 0xC6, 0x7C, 0x00 }, // 48 '0'
    .{ 0x18, 0x38, 0x18, 0x18, 0x18, 0x18, 0x7E, 0x00 }, // 49 '1'
    .{ 0x7C, 0xC6, 0x06, 0x1C, 0x30, 0x60, 0xFE, 0x00 }, // 50 '2'
    .{ 0x7C, 0xC6, 0x06, 0x3C, 0x06, 0xC6, 0x7C, 0x00 }, // 51 '3'
    .{ 0x1C, 0x3C, 0x6C, 0xCC, 0xFE, 0x0C, 0x0C, 0x00 }, // 52 '4'
    .{ 0xFE, 0xC0, 0xFC, 0x06, 0x06, 0xC6, 0x7C, 0x00 }, // 53 '5'
    .{ 0x3C, 0x60, 0xC0, 0xFC, 0xC6, 0xC6, 0x7C, 0x00 }, // 54 '6'
    .{ 0xFE, 0xC6, 0x0C, 0x18, 0x30, 0x30, 0x30, 0x00 }, // 55 '7'
    .{ 0x7C, 0xC6, 0xC6, 0x7C, 0xC6, 0xC6, 0x7C, 0x00 }, // 56 '8'
    .{ 0x7C, 0xC6, 0xC6, 0x7E, 0x06, 0x0C, 0x78, 0x00 }, // 57 '9'
    .{ 0x00, 0x18, 0x18, 0x00, 0x00, 0x18, 0x18, 0x00 }, // 58 ':'
    .{ 0x00, 0x18, 0x18, 0x00, 0x00, 0x18, 0x18, 0x30 }, // 59 ';'
    .{ 0x0C, 0x18, 0x30, 0x60, 0x30, 0x18, 0x0C, 0x00 }, // 60 '<'
    .{ 0x00, 0x00, 0x7E, 0x00, 0x7E, 0x00, 0x00, 0x00 }, // 61 '='
    .{ 0x60, 0x30, 0x18, 0x0C, 0x18, 0x30, 0x60, 0x00 }, // 62 '>'
    .{ 0x7C, 0xC6, 0x0C, 0x18, 0x18, 0x00, 0x18, 0x00 }, // 63 '?'
    .{ 0x7C, 0xC6, 0xDE, 0xDE, 0xDC, 0xC0, 0x7C, 0x00 }, // 64 '@'
    .{ 0x38, 0x6C, 0xC6, 0xC6, 0xFE, 0xC6, 0xC6, 0x00 }, // 65 'A'
    .{ 0xFC, 0xC6, 0xC6, 0xFC, 0xC6, 0xC6, 0xFC, 0x00 }, // 66 'B'
    .{ 0x7C, 0xC6, 0xC0, 0xC0, 0xC0, 0xC6, 0x7C, 0x00 }, // 67 'C'
    .{ 0xF8, 0xCC, 0xC6, 0xC6, 0xC6, 0xCC, 0xF8, 0x00 }, // 68 'D'
    .{ 0xFE, 0xC0, 0xC0, 0xF8, 0xC0, 0xC0, 0xFE, 0x00 }, // 69 'E'
    .{ 0xFE, 0xC0, 0xC0, 0xF8, 0xC0, 0xC0, 0xC0, 0x00 }, // 70 'F'
    .{ 0x7C, 0xC6, 0xC0, 0xCE, 0xC6, 0xC6, 0x7E, 0x00 }, // 71 'G'
    .{ 0xC6, 0xC6, 0xC6, 0xFE, 0xC6, 0xC6, 0xC6, 0x00 }, // 72 'H'
    .{ 0x7E, 0x18, 0x18, 0x18, 0x18, 0x18, 0x7E, 0x00 }, // 73 'I'
    .{ 0x1E, 0x06, 0x06, 0x06, 0xC6, 0xC6, 0x7C, 0x00 }, // 74 'J'
    .{ 0xC6, 0xCC, 0xD8, 0xF0, 0xD8, 0xCC, 0xC6, 0x00 }, // 75 'K'
    .{ 0xC0, 0xC0, 0xC0, 0xC0, 0xC0, 0xC0, 0xFE, 0x00 }, // 76 'L'
    .{ 0xC6, 0xEE, 0xFE, 0xD6, 0xC6, 0xC6, 0xC6, 0x00 }, // 77 'M'
    .{ 0xC6, 0xE6, 0xF6, 0xDE, 0xCE, 0xC6, 0xC6, 0x00 }, // 78 'N'
    .{ 0x7C, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 79 'O'
    .{ 0xFC, 0xC6, 0xC6, 0xFC, 0xC0, 0xC0, 0xC0, 0x00 }, // 80 'P'
    .{ 0x7C, 0xC6, 0xC6, 0xC6, 0xD6, 0xCC, 0x76, 0x00 }, // 81 'Q'
    .{ 0xFC, 0xC6, 0xC6, 0xFC, 0xD8, 0xCC, 0xC6, 0x00 }, // 82 'R'
    .{ 0x7C, 0xC6, 0xC0, 0x7C, 0x06, 0xC6, 0x7C, 0x00 }, // 83 'S'
    .{ 0xFE, 0x18, 0x18, 0x18, 0x18, 0x18, 0x18, 0x00 }, // 84 'T'
    .{ 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 85 'U'
    .{ 0xC6, 0xC6, 0xC6, 0xC6, 0x6C, 0x38, 0x10, 0x00 }, // 86 'V'
    .{ 0xC6, 0xC6, 0xC6, 0xD6, 0xFE, 0xEE, 0xC6, 0x00 }, // 87 'W'
    .{ 0xC6, 0x6C, 0x38, 0x38, 0x6C, 0xC6, 0xC6, 0x00 }, // 88 'X'
    .{ 0xC6, 0xC6, 0x6C, 0x38, 0x18, 0x18, 0x18, 0x00 }, // 89 'Y'
    .{ 0xFE, 0x06, 0x0C, 0x18, 0x30, 0x60, 0xFE, 0x00 }, // 90 'Z'
    .{ 0x3C, 0x30, 0x30, 0x30, 0x30, 0x30, 0x3C, 0x00 }, // 91 '['
    .{ 0xC0, 0x60, 0x30, 0x18, 0x0C, 0x06, 0x02, 0x00 }, // 92 '\'
    .{ 0x3C, 0x0C, 0x0C, 0x0C, 0x0C, 0x0C, 0x3C, 0x00 }, // 93 ']'
    .{ 0x10, 0x38, 0x6C, 0xC6, 0x00, 0x00, 0x00, 0x00 }, // 94 '^'
    .{ 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xFE, 0x00 }, // 95 '_'
    .{ 0x30, 0x18, 0x0C, 0x00, 0x00, 0x00, 0x00, 0x00 }, // 96 '`'
    .{ 0x00, 0x00, 0x7C, 0x06, 0x7E, 0xC6, 0x7E, 0x00 }, // 97 'a'
    .{ 0xC0, 0xC0, 0xFC, 0xC6, 0xC6, 0xC6, 0xFC, 0x00 }, // 98 'b'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xC0, 0xC6, 0x7C, 0x00 }, // 99 'c'
    .{ 0x06, 0x06, 0x7E, 0xC6, 0xC6, 0xC6, 0x7E, 0x00 }, // 100 'd'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xFE, 0xC0, 0x7C, 0x00 }, // 101 'e'
    .{ 0x1C, 0x30, 0x7C, 0x30, 0x30, 0x30, 0x30, 0x00 }, // 102 'f'
    .{ 0x00, 0x00, 0x7E, 0xC6, 0xC6, 0x7E, 0x06, 0x7C }, // 103 'g'
    .{ 0xC0, 0xC0, 0xFC, 0xC6, 0xC6, 0xC6, 0xC6, 0x00 }, // 104 'h'
    .{ 0x18, 0x00, 0x38, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 105 'i'
    .{ 0x0C, 0x00, 0x1C, 0x0C, 0x0C, 0xCC, 0xCC, 0x78 }, // 106 'j'
    .{ 0xC0, 0xC0, 0xCC, 0xD8, 0xF0, 0xD8, 0xCC, 0x00 }, // 107 'k'
    .{ 0x38, 0x18, 0x18, 0x18, 0x18, 0x18, 0x3C, 0x00 }, // 108 'l'
    .{ 0x00, 0x00, 0xCC, 0xFE, 0xD6, 0xC6, 0xC6, 0x00 }, // 109 'm'
    .{ 0x00, 0x00, 0xFC, 0xC6, 0xC6, 0xC6, 0xC6, 0x00 }, // 110 'n'
    .{ 0x00, 0x00, 0x7C, 0xC6, 0xC6, 0xC6, 0x7C, 0x00 }, // 111 'o'
    .{ 0x00, 0x00, 0xFC, 0xC6, 0xC6, 0xFC, 0xC0, 0xC0 }, // 112 'p'
    .{ 0x00, 0x00, 0x7E, 0xC6, 0xC6, 0x7E, 0x06, 0x06 }, // 113 'q'
    .{ 0x00, 0x00, 0xDC, 0xE6, 0xC0, 0xC0, 0xC0, 0x00 }, // 114 'r'
    .{ 0x00, 0x00, 0x7E, 0xC0, 0x7C, 0x06, 0xFC, 0x00 }, // 115 's'
    .{ 0x30, 0x30, 0x7C, 0x30, 0x30, 0x30, 0x1C, 0x00 }, // 116 't'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xC6, 0xC6, 0x7E, 0x00 }, // 117 'u'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0x6C, 0x38, 0x10, 0x00 }, // 118 'v'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xD6, 0xFE, 0x6C, 0x00 }, // 119 'w'
    .{ 0x00, 0x00, 0xC6, 0x6C, 0x38, 0x6C, 0xC6, 0x00 }, // 120 'x'
    .{ 0x00, 0x00, 0xC6, 0xC6, 0xC6, 0x7E, 0x06, 0x7C }, // 121 'y'
    .{ 0x00, 0x00, 0xFE, 0x0C, 0x38, 0x60, 0xFE, 0x00 }, // 122 'z'
    .{ 0x1C, 0x30, 0x30, 0xE0, 0x30, 0x30, 0x1C, 0x00 }, // 123 '{'
    .{ 0x18, 0x18, 0x18, 0x00, 0x18, 0x18, 0x18, 0x00 }, // 124 '|'
    .{ 0xE0, 0x30, 0x30, 0x1C, 0x30, 0x30, 0xE0, 0x00 }, // 125 '}'
    .{ 0x76, 0xDC, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00 }, // 126 '~'
};

/// Generates an RGBA8 pixel buffer (ATLAS_WIDTH x ATLAS_HEIGHT x 4 bytes) containing
/// all printable ASCII glyphs rendered in white with alpha 0 or 255.
pub fn generateFontAtlasRgba8(allocator: std.mem.Allocator) ![]u8 {
    const pixels = try allocator.alloc(u8, ATLAS_WIDTH * ATLAS_HEIGHT * 4);
    @memset(pixels, 0);

    for (FONT_8X8, 0..) |glyph, idx| {
        const col: u32 = @intCast(idx % ATLAS_COLS);
        const row: u32 = @intCast(idx / ATLAS_COLS);
        const base_x = col * GLYPH_W;
        const base_y = row * GLYPH_H;

        for (0..GLYPH_H) |gy| {
            const bits = glyph[gy];
            for (0..GLYPH_W) |gx| {
                const mask: u8 = @as(u8, 0x80) >> @intCast(gx);
                if ((bits & mask) != 0) {
                    const px = base_x + @as(u32, @intCast(gx));
                    const py = base_y + @as(u32, @intCast(gy));
                    const offset = (py * ATLAS_WIDTH + px) * 4;
                    pixels[offset + 0] = 255;
                    pixels[offset + 1] = 255;
                    pixels[offset + 2] = 255;
                    pixels[offset + 3] = 255;
                }
            }
        }
    }
    return pixels;
}

/// Returns normalized atlas UV coordinates for an ASCII character.
/// Non-ASCII or control characters fall back to space (' ').
/// Decodes the UTF-8 code point at `i.*` and advances `i.*` past it. A malformed byte yields
/// U+FFFD and consumes exactly one byte, so a text run always makes progress and one code point is
/// always one glyph (previously every byte of a multi-byte character became its own glyph).
pub fn nextCodepoint(text: []const u8, i: *usize) u21 {
    const len = std.unicode.utf8ByteSequenceLength(text[i.*]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    if (i.* + len > text.len) {
        i.* += 1;
        return 0xFFFD;
    }
    const cp = std.unicode.utf8Decode(text[i.* .. i.* + len]) catch {
        i.* += 1;
        return 0xFFFD;
    };
    i.* += len;
    return cp;
}

/// Maps a code point to the ASCII glyph used to draw it: printable ASCII as is, everything the
/// atlas lacks as `?` (visible) instead of a blank.
pub fn atlasChar(cp: u21) u8 {
    return if (cp >= 32 and cp <= 126) @intCast(cp) else '?';
}

/// Vertical distance between consecutive lines at pixel `scale` (glyph height plus 2 px of leading).
pub fn lineAdvance(scale: f32) f32 {
    return @as(f32, @floatFromInt(GLYPH_H)) * scale + 2.0 * scale;
}

pub fn glyphUv(ch: u8) UvRect {
    const idx: u32 = if (ch >= 32 and ch <= 126) ch - 32 else 0;
    const col: u32 = idx % ATLAS_COLS;
    const row: u32 = idx / ATLAS_COLS;
    const x0 = @as(f32, @floatFromInt(col * GLYPH_W));
    const y0 = @as(f32, @floatFromInt(row * GLYPH_H));
    const aw = @as(f32, @floatFromInt(ATLAS_WIDTH));
    const ah = @as(f32, @floatFromInt(ATLAS_HEIGHT));
    return .{
        .u0 = x0 / aw,
        .v0 = y0 / ah,
        .u1 = (x0 + @as(f32, @floatFromInt(GLYPH_W))) / aw,
        .v1 = (y0 + @as(f32, @floatFromInt(GLYPH_H))) / ah,
    };
}

/// One laid-out glyph. Measure, draw, cursor, and selection all read this record.
pub const LayoutGlyph = struct {
    codepoint: u21,
    byte_index: usize,
    x: f32,
    y: f32,
    advance: f32,
    /// Grapheme that owns this glyph. Combining marks share the base cluster.
    cluster: usize = 0,
};

/// One grapheme in the shared layout. Cursor and selection stop only on these boundaries.
pub const LayoutCluster = struct {
    byte_start: usize,
    byte_end: usize,
    x: f32,
    y: f32,
    advance: f32,
};

/// Inputs of an optional layout provider. The simple profile ignores language and uses `direction`.
pub const LayoutRequest = struct {
    text: []const u8,
    scale: f32 = 1,
    language: []const u8 = "",
    direction: clusters.Direction = .auto,
    max_width: f32 = 0,
};

/// Optional layout provider. A shaping library implements this and returns the same layout record
/// the atlas, cursor, selection, and accessibility consumers already read.
pub const LayoutProvider = struct {
    ctx: ?*anyopaque = null,
    layout: *const fn (ctx: ?*anyopaque, allocator: std.mem.Allocator, request: LayoutRequest) anyerror!TextLayout,
};

/// Shared layout for the bitmap atlas. Glyphs stay one per code point. Clusters, cursor, and
/// selection follow graphemes. Arabic letters are shaped and right-to-left runs are reordered.
pub const TextLayout = struct {
    glyphs: []LayoutGlyph,
    clusters: []LayoutCluster = &.{},
    size: TextSize,
    scale: f32,
    source: []const u8 = "",

    pub fn deinit(self: *TextLayout, allocator: std.mem.Allocator) void {
        allocator.free(self.glyphs);
        if (self.clusters.len > 0) allocator.free(self.clusters);
        self.* = undefined;
    }

    /// Byte index of the caret nearest `x` on the line nearest `y`. The result is a grapheme boundary.
    pub fn cursorAt(self: *const TextLayout, x: f32, y: f32) usize {
        if (self.clusters.len == 0) return 0;
        const line_h = lineAdvance(self.scale);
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

    /// Inclusive-exclusive byte range between two caret positions, expanded to whole graphemes.
    pub fn selection(self: *const TextLayout, start: usize, end: usize) struct { start: usize, end: usize } {
        var a = @min(start, end);
        var b = @max(start, end);
        a = clusters.snapGrapheme(self.source, a);
        const snapped = clusters.snapGrapheme(self.source, b);
        if (snapped != b) b = clusters.nextGrapheme(self.source, snapped);
        return .{ .start = a, .end = b };
    }
};

/// Builds the bitmap layout used by `measureText`, `emitTextQuads`, cursor, and selection.
pub fn layoutText(allocator: std.mem.Allocator, text: []const u8, scale: f32) !TextLayout {
    return layoutTextDirected(allocator, text, scale, .auto);
}

/// Same layout as `layoutText`, with an explicit paragraph direction.
pub fn layoutTextDirected(allocator: std.mem.Allocator, text: []const u8, scale: f32, direction: clusters.Direction) !TextLayout {
    const s = if (scale > 0.0) scale else 1.0;
    const advance = @as(f32, @floatFromInt(GLYPH_W)) * s;
    const step_y = lineAdvance(s);
    var glyphs: std.ArrayList(LayoutGlyph) = .empty;
    errdefer glyphs.deinit(allocator);
    var cluster_list: std.ArrayList(LayoutCluster) = .empty;
    errdefer cluster_list.deinit(allocator);
    var x: f32 = 0;
    var y: f32 = 0;
    var max_w: f32 = 0;
    var lines: f32 = 1;
    var line_cluster_start: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        const cluster_end = clusters.nextGrapheme(text, i);
        var scan = i;
        const first = nextCodepoint(text, &scan);
        if (first == '\n' or first == '\r') {
            try reorderLine(allocator, glyphs.items, cluster_list.items, line_cluster_start, direction);
            if (x > max_w) max_w = x;
            x = 0;
            y += step_y;
            lines += 1;
            i = cluster_end;
            line_cluster_start = cluster_list.items.len;
            continue;
        }
        const cluster_index = cluster_list.items.len;
        const cluster_x = x;
        var cluster_advance: f32 = 0;
        var prev_letter: ?u21 = previousLetter(text, i);
        var cursor = i;
        while (cursor < cluster_end) {
            const start = cursor;
            const raw = nextCodepoint(text, &cursor);
            const next_letter = nextLetter(text, cursor);
            const cp = clusters.shapeArabic(prev_letter, raw, next_letter);
            if (clusters.isRtl(raw) or clusters.shapeArabic(null, raw, null) != raw) prev_letter = raw;
            const glyph_advance: f32 = if (clusters.extendsGrapheme(raw) and start != i) 0 else advance;
            try glyphs.append(allocator, .{
                .codepoint = cp,
                .byte_index = start,
                .x = cluster_x + cluster_advance,
                .y = y,
                .advance = glyph_advance,
                .cluster = cluster_index,
            });
            cluster_advance += glyph_advance;
        }
        try cluster_list.append(allocator, .{
            .byte_start = i,
            .byte_end = cluster_end,
            .x = cluster_x,
            .y = y,
            .advance = cluster_advance,
        });
        x += cluster_advance;
        i = cluster_end;
    }
    try reorderLine(allocator, glyphs.items, cluster_list.items, line_cluster_start, direction);
    if (x > max_w) max_w = x;
    const line_h = @as(f32, @floatFromInt(GLYPH_H)) * s;
    return .{
        .glyphs = try glyphs.toOwnedSlice(allocator),
        .clusters = try cluster_list.toOwnedSlice(allocator),
        .size = .{ .width = max_w, .height = lines * line_h + (lines - 1) * 2.0 * s },
        .scale = s,
        .source = text,
    };
}

/// Runs `provider` when it is set. A null provider uses the simple profile.
pub fn layoutWith(provider: ?LayoutProvider, allocator: std.mem.Allocator, request: LayoutRequest) !TextLayout {
    if (provider) |active| return active.layout(active.ctx, allocator, request);
    return layoutTextDirected(allocator, request.text, request.scale, request.direction);
}

fn previousLetter(text: []const u8, pos: usize) ?u21 {
    if (pos == 0) return null;
    const start = clusters.prevGrapheme(text, pos);
    var i = start;
    var last: ?u21 = null;
    while (i < pos) {
        const cp = nextCodepoint(text, &i);
        if (!clusters.extendsGrapheme(cp)) last = cp;
    }
    return last;
}

fn nextLetter(text: []const u8, pos: usize) ?u21 {
    var i = pos;
    while (i < text.len) {
        const cp = nextCodepoint(text, &i);
        if (cp == '\n' or cp == '\r') return null;
        if (!clusters.extendsGrapheme(cp)) return cp;
    }
    return null;
}

fn reorderLine(
    allocator: std.mem.Allocator,
    glyphs: []LayoutGlyph,
    all_clusters: []LayoutCluster,
    line_start: usize,
    direction: clusters.Direction,
) !void {
    const line_clusters = all_clusters[line_start..];
    if (line_clusters.len == 0) return;
    const codepoints = try allocator.alloc(u21, line_clusters.len);
    defer allocator.free(codepoints);
    for (line_clusters, 0..) |cluster, index| {
        codepoints[index] = clusterCodepoint(glyphs, cluster);
    }
    const order = try clusters.visualOrder(allocator, codepoints, direction);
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

fn clusterCodepoint(glyphs: []const LayoutGlyph, cluster: LayoutCluster) u21 {
    for (glyphs) |glyph| {
        if (glyph.byte_index == cluster.byte_start) return glyph.codepoint;
    }
    return 0xFFFD;
}

/// Measures the bounding box of `text` at the given `scale` (1.0 = 8px, 2.0 = 16px).
/// Combining marks do not add width. The result matches `layoutText`.
pub fn measureText(text: []const u8, scale: f32) TextSize {
    const s = if (scale > 0.0) scale else 1.0;
    const advance = @as(f32, @floatFromInt(GLYPH_W)) * s;
    const line_h = @as(f32, @floatFromInt(GLYPH_H)) * s;
    var max_w: f32 = 0;
    var cur_w: f32 = 0;
    var lines: f32 = 1;
    var i: usize = 0;
    while (i < text.len) {
        const cluster_end = clusters.nextGrapheme(text, i);
        var scan = i;
        const first = nextCodepoint(text, &scan);
        if (first == '\n' or first == '\r') {
            if (cur_w > max_w) max_w = cur_w;
            cur_w = 0;
            lines += 1;
        } else {
            var cursor = i;
            while (cursor < cluster_end) {
                const start = cursor;
                const glyph = nextCodepoint(text, &cursor);
                if (start == i or !clusters.extendsGrapheme(glyph)) cur_w += advance;
            }
        }
        i = cluster_end;
    }
    if (cur_w > max_w) max_w = cur_w;
    return .{
        .width = max_w,
        .height = lines * line_h + (lines - 1) * 2.0 * s,
    };
}

/// Measures the bounding box of `text` for a target pixel height (`font_size_px`).
pub fn measureTextScaled(text: []const u8, font_size_px: f32) TextSize {
    const scale = if (font_size_px > 0.0) font_size_px / @as(f32, @floatFromInt(GLYPH_H)) else 1.0;
    return measureText(text, scale);
}

/// Appends textured glyph quads for `text` at `(x, y)` for a target pixel height (`font_size_px`).
pub fn emitTextQuadsScaled(
    allocator: std.mem.Allocator,
    out_quads: *std.ArrayList(TextQuad),
    x: f32,
    y: f32,
    text: []const u8,
    font_size_px: f32,
    color: graphics.Color,
) !void {
    const scale = if (font_size_px > 0.0) font_size_px / @as(f32, @floatFromInt(GLYPH_H)) else 1.0;
    return emitTextQuads(allocator, out_quads, x, y, text, scale, color);
}

/// Appends textured glyph quads for `text` at `(x, y)` with `scale` and `color`.
pub fn emitTextQuads(
    allocator: std.mem.Allocator,
    out_quads: *std.ArrayList(TextQuad),
    x: f32,
    y: f32,
    text: []const u8,
    scale: f32,
    color: graphics.Color,
) !void {
    const s = if (scale > 0.0) scale else 1.0;
    const gw = @as(f32, @floatFromInt(GLYPH_W)) * s;
    const gh = @as(f32, @floatFromInt(GLYPH_H)) * s;
    var layout = try layoutText(allocator, text, s);
    defer layout.deinit(allocator);
    for (layout.glyphs) |glyph| {
        if (glyph.codepoint == ' ') continue;
        const uv = glyphUv(atlasChar(glyph.codepoint));
        try out_quads.append(allocator, .{
            .x = x + glyph.x,
            .y = y + glyph.y,
            .width = gw,
            .height = gh,
            .u0 = uv.u0,
            .v0 = uv.v0,
            .u1 = uv.u1,
            .v1 = uv.v1,
            .color = color,
        });
    }
}
