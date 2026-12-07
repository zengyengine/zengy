//! Example 03: Flex layout with row/column, flex_wrap, align_self, and justify_content.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const row = try ctx.addPanel(null, "toolbar_wrap", .{
        .layout_mode = .flex,
        .direction = .row,
        .flex_wrap = .wrap,
        .align_items = .start,
        .justify_content = .space_between,
        .gap = 8,
        .padding = 12,
        .width = 240,
        .height = 200,
    });

    const a = try ctx.addButton(row, "btn_a", "Alpha", "a", .{ .width = 100, .height = 36 });
    const b = try ctx.addButton(row, "btn_b", "Beta", "b", .{ .width = 100, .height = 36 });
    const c = try ctx.addButton(row, "btn_c", "Gamma", "c", .{
        .width = 100,
        .height = 36,
        .align_self = .center,
    });

    ctx.step(1.0 / 60.0);
    const ra = ctx.rt.tree.nodes.items[a].layout;
    const rb = ctx.rt.tree.nodes.items[b].layout;
    const rc = ctx.rt.tree.nodes.items[c].layout;
    try std.testing.expect(rb.x > ra.x);
    try std.testing.expect(rc.y > ra.y);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
