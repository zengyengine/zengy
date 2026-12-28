//! Lightweight rich-text span parser that safely escapes malformed markup as plain text.
//!
//! - `[color=#RRGGBB]` ... `[/color]` colors text.
//! - `[icon=name]` draws a built-in icon.
//! - `[image=ID]` or `[image=ID WIDTHxHEIGHT]` draws a texture, as high as the text unless a size is given.
//! - `[node=child-id]` places a child node whose position is `.in_text`.
//! - `[link=id]` ... `[/link]` marks a clickable span. The hit region covers the glyphs, not neighboring spaces.
//! - `\n` starts a new line.

const std = @import("std");
const graphics = @import("graphics");

/// Parsed segment produced by `parseRichText`.
pub const RichTextSpan = union(enum) {
    text: struct {
        slice: []const u8,
        color: ?graphics.Color = null,
        /// Link target from `[link=id]`. Null when the span is not a link.
        link: ?[]const u8 = null,
    },
    icon: []const u8,
    image: InlineImage,
    /// ID of a child node.
    node: []const u8,
    line_break: void,
};

/// Texture inside a line of text.
pub const InlineImage = struct {
    texture_id: u64,
    /// Width and height in logical pixels. Null gives a square as high as the text.
    size: ?[2]f32 = null,
};

fn parseHexColor(hex: []const u8) ?graphics.Color {
    if (hex.len != 7 or hex[0] != '#') return null;
    const r = std.fmt.parseInt(u8, hex[1..3], 16) catch return null;
    const g = std.fmt.parseInt(u8, hex[3..5], 16) catch return null;
    const b = std.fmt.parseInt(u8, hex[5..7], 16) catch return null;
    return .{
        .r = @as(f32, @floatFromInt(r)) / 255.0,
        .g = @as(f32, @floatFromInt(g)) / 255.0,
        .b = @as(f32, @floatFromInt(b)) / 255.0,
        .a = 1.0,
    };
}

/// Reads the spans of a text one by one, without allocating. The spans borrow from `input`.
/// Malformed or unclosed `[` tags are read as literal text.
pub const Iterator = struct {
    input: []const u8,
    pos: usize = 0,
    color: ?graphics.Color = null,
    link: ?[]const u8 = null,

    pub fn next(self: *Iterator) ?RichTextSpan {
        const start = self.pos;
        var i = start;
        while (i < self.input.len) : (i += 1) {
            const at_break = self.input[i] == '\n';
            const tag = if (at_break) null else self.tagAt(i);
            if (!at_break and tag == null) continue;
            // Text before the tag comes first; the next call reads the tag itself.
            if (i > start) break;
            if (at_break) {
                self.pos = i + 1;
                return .line_break;
            }
            self.pos = tag.?.end;
            switch (tag.?.kind) {
                .color => |color| {
                    self.color = color;
                    return self.next();
                },
                .link => |link| {
                    self.link = link;
                    return self.next();
                },
                .span => |span| return span,
            }
        }
        if (i == start) return null;
        self.pos = i;
        return .{ .text = .{ .slice = self.input[start..i], .color = self.color, .link = self.link } };
    }

    const Tag = struct {
        kind: union(enum) { color: ?graphics.Color, link: ?[]const u8, span: RichTextSpan },
        end: usize,
    };

    fn tagAt(self: *const Iterator, start: usize) ?Tag {
        if (self.input[start] != '[') return null;
        const close = std.mem.indexOfScalarPos(u8, self.input, start + 1, ']') orelse return null;
        const tag = self.input[start + 1 .. close];
        const end = close + 1;
        if (std.mem.eql(u8, tag, "/color")) return .{ .kind = .{ .color = null }, .end = end };
        if (std.mem.eql(u8, tag, "/link")) return .{ .kind = .{ .link = null }, .end = end };
        if (std.mem.startsWith(u8, tag, "link=")) {
            const id = tag["link=".len..];
            if (id.len == 0) return null;
            return .{ .kind = .{ .link = id }, .end = end };
        }
        const equals = std.mem.indexOfScalar(u8, tag, '=') orelse return null;
        const name = tag[0..equals];
        const value = tag[equals + 1 ..];
        if (value.len == 0) return null;
        if (std.mem.eql(u8, name, "color")) return .{ .kind = .{ .color = parseHexColor(value) orelse return null }, .end = end };
        const span: RichTextSpan = if (std.mem.eql(u8, name, "icon"))
            .{ .icon = value }
        else if (std.mem.eql(u8, name, "node"))
            .{ .node = value }
        else if (std.mem.eql(u8, name, "image"))
            .{ .image = parseImage(value) orelse return null }
        else
            return null;
        return .{ .kind = .{ .span = span }, .end = end };
    }
};

/// Reads `ID` or `ID WIDTHxHEIGHT`.
fn parseImage(value: []const u8) ?InlineImage {
    var parts = std.mem.splitScalar(u8, value, ' ');
    const id = std.fmt.parseInt(u64, parts.first(), 10) catch return null;
    const size = parts.next() orelse return .{ .texture_id = id };
    if (parts.next() != null) return null;
    const cross = std.mem.indexOfScalar(u8, size, 'x') orelse return null;
    const width = std.fmt.parseInt(u16, size[0..cross], 10) catch return null;
    const height = std.fmt.parseInt(u16, size[cross + 1 ..], 10) catch return null;
    return .{ .texture_id = id, .size = .{ @floatFromInt(width), @floatFromInt(height) } };
}

/// Parses `input` into `out_spans` referencing slices of `input`.
/// Malformed or unclosed `[` tags are emitted safely as literal text without failing.
pub fn parseRichText(allocator: std.mem.Allocator, input: []const u8, out_spans: *std.ArrayList(RichTextSpan)) !void {
    var it: Iterator = .{ .input = input };
    while (it.next()) |span| try out_spans.append(allocator, span);
}
