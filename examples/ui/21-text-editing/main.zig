//! Example 21: Textbox UTF-8 input, backspace editing, and password mask_char rendering.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const tb = try ctx.rt.tree.createNode(null, .{
        .id = "token_input",
        .kind = .textbox,
        .text = "",
        .placeholder = "Enter access key",
        .focusable = true,
        .mask_char = '*',
        .style = .{ .width = 260, .height = 36 },
    });
    ctx.rt.tree.focused_node = tb;

    _ = try ctx.rt.tree.handleTextInput("abc");
    _ = try ctx.rt.tree.handleBackspace();
    _ = try ctx.rt.tree.handleTextInput("Z");
    try std.testing.expectEqualStrings("abZ", ctx.rt.tree.nodes.items[tb].text);

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
