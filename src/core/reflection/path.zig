//! Canonical property paths for reflected values (`core/reflection/path`, milestone A01).
//!
//! A path addresses one value inside a reflected tree. Segments are separated by `.`. An array element
//! is addressed by its decimal index, written either as a bracket segment (`items[0]`) or as a dotted
//! segment (`items.0`); both forms name the same value. Optionals are transparent and consume no segment.
//!
//! A field name that contains `.`, `[`, `]` or `\` is escaped with a backslash, so `bag\.items` addresses a
//! field named `bag.items`. Only those four characters can follow a backslash. Any other escape, an
//! unterminated escape, an empty segment, a stray `]`, or text after a bracket index is rejected, which
//! keeps every accepted path unambiguous and leaves room for future escapes.
//!
//! Limits: a path is at most `max_bytes` bytes long, counting escapes, and has at most `max_segments`
//! segments. Longer paths fail before any lookup, so hostile input costs bounded work.

const std = @import("std");
const native = @import("native.zig");

/// Maximum length of a path in bytes, counting escape backslashes and brackets.
pub const max_bytes: usize = 512;
/// Maximum number of segments of a path. It equals the reflection depth limit.
pub const max_segments: usize = native.max_depth;

/// Errors reported when a path text cannot be parsed.
pub const ParseError = error{
    /// The path text is empty.
    EmptyPropertyPath,
    /// The text is not a well-formed path: an empty segment, an invalid escape, or a malformed index.
    InvalidPath,
    /// The text is longer than `max_bytes`.
    PathTooLong,
    /// The path has more than `max_segments` segments.
    PathTooDeep,
};

/// A parsed path. Decoded segment names are stored inside the value, so a `Path` owns its text and can
/// be copied or returned by value.
pub const Path = struct {
    /// Decoded bytes of every segment, stored back to back.
    storage: [max_bytes]u8 = undefined,
    /// Number of bytes of `storage` in use.
    used: usize = 0,
    /// Location of each segment inside `storage`.
    spans: [max_segments]Span = undefined,
    /// Number of segments.
    count: usize = 0,

    const Span = struct { start: usize, len: usize };

    /// Returns the number of segments. A parsed path has at least one.
    pub fn len(self: *const Path) usize {
        return self.count;
    }

    /// Returns the decoded text of segment `index`, which must be below `len()`. An index segment holds its digits.
    pub fn segment(self: *const Path, index: usize) []const u8 {
        const span = self.spans[index];
        return self.storage[span.start..][0..span.len];
    }

    fn appendByte(self: *Path, byte: u8) ParseError!void {
        if (self.used == max_bytes) return error.PathTooLong;
        self.storage[self.used] = byte;
        self.used += 1;
    }

    fn pushSpan(self: *Path, start: usize) ParseError!void {
        if (self.used == start) return error.InvalidPath;
        if (self.count == max_segments) return error.PathTooDeep;
        self.spans[self.count] = .{ .start = start, .len = self.used - start };
        self.count += 1;
    }
};

/// Parser state: what the next character may be.
const State = enum { start, after_dot, after_name, after_index };

/// Parses `text` into segments, decoding escapes and turning `[n]` indexes into segments.
/// Fails with `EmptyPropertyPath`, `PathTooLong`, `PathTooDeep` or `InvalidPath`; see the module
/// comment for the grammar.
pub fn parse(text: []const u8) ParseError!Path {
    if (text.len == 0) return error.EmptyPropertyPath;
    if (text.len > max_bytes) return error.PathTooLong;
    var path: Path = .{};
    var state: State = .start;
    var pos: usize = 0;
    while (pos < text.len) {
        switch (text[pos]) {
            '.' => {
                if (state != .after_name and state != .after_index) return error.InvalidPath;
                state = .after_dot;
                pos += 1;
            },
            '[' => {
                // A bracket follows the start of the path, a name or another index, never a dot.
                if (state == .after_dot) return error.InvalidPath;
                pos += 1;
                const start = path.used;
                const digits_start = pos;
                while (pos < text.len and std.ascii.isDigit(text[pos])) : (pos += 1) try path.appendByte(text[pos]);
                if (pos == digits_start or pos >= text.len or text[pos] != ']') return error.InvalidPath;
                pos += 1;
                try path.pushSpan(start);
                state = .after_index;
            },
            ']' => return error.InvalidPath,
            else => {
                if (state == .after_index) return error.InvalidPath;
                const start = path.used;
                try readName(&path, text, &pos);
                try path.pushSpan(start);
                state = .after_name;
            },
        }
    }
    if (state == .after_dot) return error.InvalidPath;
    return path;
}

/// Decodes one field name starting at `pos.*`, stopping before the next `.` or `[`.
fn readName(path: *Path, text: []const u8, pos: *usize) ParseError!void {
    while (pos.* < text.len) {
        switch (text[pos.*]) {
            '.', '[' => return,
            ']' => return error.InvalidPath,
            '\\' => {
                if (pos.* + 1 >= text.len or !isEscapable(text[pos.* + 1])) return error.InvalidPath;
                try path.appendByte(text[pos.* + 1]);
                pos.* += 2;
            },
            else => |byte| {
                try path.appendByte(byte);
                pos.* += 1;
            },
        }
    }
}

/// True for the characters that a backslash escape may name.
fn isEscapable(byte: u8) bool {
    return byte == '.' or byte == '[' or byte == ']' or byte == '\\';
}

/// Appends `name` to `out`, escaping the characters that have meaning in a path, so that the appended text
/// parses back to `name` as one segment. Use it to build canonical paths from field names.
pub fn appendEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8) std.mem.Allocator.Error!void {
    for (name) |byte| {
        if (isEscapable(byte)) try out.append(allocator, '\\');
        try out.append(allocator, byte);
    }
}

test "paths accept bracket and dotted indexes as the same segments" {
    const testing = std.testing;
    const bracketed = try parse("inventory.items[0].amount");
    const dotted = try parse("inventory.items.0.amount");
    try testing.expectEqual(@as(usize, 4), bracketed.len());
    try testing.expectEqual(bracketed.len(), dotted.len());
    for (0..bracketed.len()) |index| {
        try testing.expectEqualStrings(dotted.segment(index), bracketed.segment(index));
    }
    try testing.expectEqualStrings("0", bracketed.segment(2));

    const nested = try parse("grid[1][2]");
    try testing.expectEqual(@as(usize, 3), nested.len());
    try testing.expectEqualStrings("2", nested.segment(2));
    const root_index = try parse("[3].x");
    try testing.expectEqualStrings("3", root_index.segment(0));
}

test "backslash escapes address field names that contain separators" {
    const testing = std.testing;
    const escaped = try parse("bag\\.items.a\\[b\\].c\\\\d");
    try testing.expectEqual(@as(usize, 3), escaped.len());
    try testing.expectEqualStrings("bag.items", escaped.segment(0));
    try testing.expectEqualStrings("a[b]", escaped.segment(1));
    try testing.expectEqualStrings("c\\d", escaped.segment(2));

    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(testing.allocator);
    try appendEscaped(testing.allocator, &out, "bag.items[0]\\");
    const round_trip = try parse(out.items);
    try testing.expectEqual(@as(usize, 1), round_trip.len());
    try testing.expectEqualStrings("bag.items[0]\\", round_trip.segment(0));
}

test "malformed paths are rejected with a specific error" {
    const testing = std.testing;
    try testing.expectError(error.EmptyPropertyPath, parse(""));
    for ([_][]const u8{ ".a", "a.", "a..b", "a.[0]", "a[x]", "a[]", "a[0", "a[0]b", "a]", "a\\x", "a\\", "[" }) |bad| {
        try testing.expectError(error.InvalidPath, parse(bad));
    }

    var long: [max_bytes + 1]u8 = @splat('a');
    try testing.expectError(error.PathTooLong, parse(&long));
    long[max_bytes] = 'a';
    _ = try parse(long[0..max_bytes]);

    // 32 one-letter segments are the deepest accepted path; the 33rd is rejected.
    var deep: [2 * max_segments + 1]u8 = undefined;
    for (0..max_segments + 1) |index| {
        deep[2 * index] = 'a';
        if (index < max_segments) deep[2 * index + 1] = '.';
    }
    try testing.expectError(error.PathTooDeep, parse(deep[0 .. 2 * max_segments + 1]));
    const deepest = try parse(deep[0 .. 2 * max_segments - 1]);
    try testing.expectEqual(max_segments, deepest.len());
}
