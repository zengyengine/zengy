//! Example 20: Rich text span parsing with inline color/icon tags and safe escaping.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const markup = "[color=#44CC88]Connected[/color] [icon=link] Latency: [color=#FFAA33]12ms[/color]";
    var spans: std.ArrayList(ui_core.rich_text.RichTextSpan) = .empty;
    defer spans.deinit(allocator);
    try ui_core.rich_text.parseRichText(allocator, markup, &spans);
    try std.testing.expect(spans.items.len >= 4);

    _ = try ctx.rt.tree.createNode(null, .{
        .id = "rich_status",
        .kind = .label,
        .text = markup,
        .rich_text = true,
        .style = .{ .width = 360, .height = 40 },
    });

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
