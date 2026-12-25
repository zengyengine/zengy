//! Built-in single-stroke ASCII font for gizmo text. It needs no atlas or shader, so debug labels work in every
//! renderer that draws gizmo lines.
//!
//! Glyphs live on a grid 4 units wide and 6 units tall, with the baseline at zero. A glyph is a list of polylines
//! separated by spaces, and each point is two digits: x, then y. Lower case letters use the upper case shapes at
//! `small_scale`.

const std = @import("std");

/// Height of an upper case letter in grid units.
pub const cap_height: f32 = 6;
/// Horizontal distance between the origins of two glyphs in grid units.
pub const advance: f32 = 6;
/// Vertical distance between two lines of text in grid units.
pub const line_height: f32 = 9;
/// Size of lower case letters relative to upper case.
pub const small_scale: f32 = 0.75;

/// Shown for bytes without a glyph: control characters and everything outside ASCII.
const missing = "0006464000";

/// Polylines of `byte`, and the scale to draw them with.
pub fn glyph(byte: u8) struct { strokes: []const u8, scale: f32 } {
    if (std.ascii.isLower(byte)) return .{ .strokes = strokesOf(std.ascii.toUpper(byte)), .scale = small_scale };
    return .{ .strokes = strokesOf(byte), .scale = 1 };
}

/// Iterates the segments of a glyph as `{ x0, y0, x1, y1 }` in grid units.
pub const Segments = struct {
    strokes: []const u8,
    index: usize = 0,

    pub fn next(self: *Segments) ?[4]f32 {
        while (self.index + 3 < self.strokes.len) {
            const s = self.strokes[self.index..];
            if (s[2] == ' ') {
                self.index += 3;
                continue;
            }
            self.index += 2;
            return .{ digit(s[0]), digit(s[1]), digit(s[2]), digit(s[3]) };
        }
        return null;
    }

    fn digit(byte: u8) f32 {
        return @floatFromInt(byte - '0');
    }
};

fn strokesOf(byte: u8) []const u8 {
    return switch (byte) {
        ' ' => "",
        '!' => "2622 2021",
        '"' => "1614 3634",
        '#' => "1016 3036 0242 0444",
        '$' => "453616050413334241301001 2026",
        '%' => "0046 0515 3141",
        '&' => "40051626350201102042",
        '\'' => "2624",
        '(' => "36252130",
        ')' => "16252110",
        '*' => "2125 0442 0244",
        '+' => "0343 2125",
        ',' => "2110",
        '-' => "0343",
        '.' => "2021",
        '/' => "0046",
        '0' => "103041453616050110 0145",
        '1' => "152620 1030",
        '2' => "05163645440040",
        '3' => "0516364544334241301001 1333",
        '4' => "30360242",
        '5' => "460603334241301001",
        '6' => "4536160501103041423303",
        '7' => "064610",
        '8' => "13040516364544331302011030414233",
        '9' => "0110304145361605041343",
        ':' => "2122 2425",
        ';' => "2110 2425",
        '<' => "450341",
        '=' => "0242 0444",
        '>' => "054301",
        '?' => "05163645442322 2021",
        '@' => "322312213242451605011040",
        'A' => "0004264440 0242",
        'B' => "00063645443303 3342413000",
        'C' => "4536160501103041",
        'D' => "00062644422000",
        'E' => "46060040 0333",
        'F' => "460600 0333",
        'G' => "45361605011030414323",
        'H' => "0006 4046 0343",
        'I' => "1636 2620 1030",
        'J' => "4641301001",
        'K' => "0006 460340",
        'L' => "060040",
        'M' => "0006234640",
        'N' => "00064046",
        'O' => "103041453616050110",
        'P' => "00063645443303",
        'Q' => "103041453616050110 2240",
        'R' => "00063645443303 2340",
        'S' => "453616050413334241301001",
        'T' => "0646 2620",
        'U' => "060110304146",
        'V' => "062046",
        'W' => "0610233046",
        'X' => "0046 0640",
        'Y' => "062346 2320",
        'Z' => "06460040",
        '[' => "36161030",
        '\\' => "0640",
        ']' => "16363010",
        '^' => "142634",
        '_' => "0040",
        '`' => "1625",
        '{' => "36252413222130",
        '|' => "2026",
        '}' => "16252433222110",
        '~' => "03143243",
        else => missing,
    };
}

test "every printable character has a well-formed glyph" {
    for (0x21..0x7f) |byte| {
        const strokes = glyph(@intCast(byte)).strokes;
        var it = std.mem.splitScalar(u8, strokes, ' ');
        while (it.next()) |stroke| {
            try std.testing.expect(stroke.len >= 4 and stroke.len % 2 == 0);
            for (stroke, 0..) |c, i| try std.testing.expect(c >= '0' and c <= if (i % 2 == 0) @as(u8, '4') else '6');
        }
        var segments: Segments = .{ .strokes = strokes };
        var count: usize = 0;
        while (segments.next()) |_| count += 1;
        const gaps = std.mem.count(u8, strokes, " ");
        try std.testing.expectEqual((strokes.len - gaps) / 2 - (gaps + 1), count);
        try std.testing.expect(!std.mem.eql(u8, strokes, missing));
    }
    try std.testing.expectEqualStrings(missing, glyph(200).strokes);
}
