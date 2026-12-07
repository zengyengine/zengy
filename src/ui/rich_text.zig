//! Lightweight rich-text span parser (`[color=#RRGGBB]`, `[/color]`, `[icon=name]`, `\n`)
//! that safely escapes malformed markup as plain text.

const std = @import("std");
const graphics = @import("graphics");

/// Parsed segment produced by `parseRichText`.
pub const RichTextSpan = union(enum) {
    text: struct {
        slice: []const u8,
        color: ?graphics.Color = null,
    },
    icon: []const u8,
    line_break: void,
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

/// Parses `input` into `out_spans` referencing slices of `input`.
/// Malformed or unclosed `[` tags are emitted safely as literal text without failing.
pub fn parseRichText(allocator: std.mem.Allocator, input: []const u8, out_spans: *std.ArrayList(RichTextSpan)) !void {
    var active_color: ?graphics.Color = null;
    var i: usize = 0;
    var text_start: usize = 0;

    while (i < input.len) {
        if (input[i] == '\n') {
            if (i > text_start) {
                try out_spans.append(allocator, .{ .text = .{ .slice = input[text_start..i], .color = active_color } });
            }
            try out_spans.append(allocator, .{ .line_break = {} });
            i += 1;
            text_start = i;
            continue;
        }
        if (input[i] == '[') {
            if (std.mem.indexOfScalarPos(u8, input, i + 1, ']')) |close_idx| {
                const tag = input[i + 1 .. close_idx];
                if (std.mem.eql(u8, tag, "/color")) {
                    if (i > text_start) {
                        try out_spans.append(allocator, .{ .text = .{ .slice = input[text_start..i], .color = active_color } });
                    }
                    active_color = null;
                    i = close_idx + 1;
                    text_start = i;
                    continue;
                } else if (std.mem.startsWith(u8, tag, "color=")) {
                    if (parseHexColor(tag["color=".len..])) |col| {
                        if (i > text_start) {
                            try out_spans.append(allocator, .{ .text = .{ .slice = input[text_start..i], .color = active_color } });
                        }
                        active_color = col;
                        i = close_idx + 1;
                        text_start = i;
                        continue;
                    }
                } else if (std.mem.startsWith(u8, tag, "icon=") and tag.len > "icon=".len) {
                    if (i > text_start) {
                        try out_spans.append(allocator, .{ .text = .{ .slice = input[text_start..i], .color = active_color } });
                    }
                    try out_spans.append(allocator, .{ .icon = tag["icon=".len..] });
                    i = close_idx + 1;
                    text_start = i;
                    continue;
                }
            }
        }
        i += 1;
    }

    if (text_start < input.len) {
        try out_spans.append(allocator, .{ .text = .{ .slice = input[text_start..], .color = active_color } });
    }
}
