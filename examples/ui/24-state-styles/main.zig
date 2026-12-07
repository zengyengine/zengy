//! Example 24: Interactive state styles (hover, pressed, disabled, focused) and resolveStyle.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const base = ui_core.UiStyle{
        .width = 160,
        .height = 40,
        .bg_color = .{ .r = 0.18, .g = 0.22, .b = 0.28, .a = 1.0 },
        .hover_bg_color = .{ .r = 0.26, .g = 0.34, .b = 0.44, .a = 1.0 },
        .pressed_bg_color = .{ .r = 0.12, .g = 0.16, .b = 0.22, .a = 1.0 },
        .disabled_bg_color = .{ .r = 0.10, .g = 0.10, .b = 0.12, .a = 0.6 },
        .pressed_offset_y = 2.0,
    };

    const active_btn = try ctx.addButton(null, "active_btn", "Submit", "submit", base);
    _ = try ctx.rt.tree.createNode(null, .{
        .id = "disabled_btn",
        .kind = .button,
        .text = "Locked",
        .disabled = true,
        .style = base,
    });

    const th = ui_core.theme.UiTheme.dark();
    const resolved = th.resolveStyle(base, .{ .hovered = true, .focused = true });
    try std.testing.expect(resolved.bg_color.r > base.bg_color.r);

    ctx.step(1.0 / 60.0);
    const r = ctx.rt.tree.nodes.items[active_btn].layout;
    _ = ctx.rt.tree.updatePointer(r.x + 10, r.y + 10, true, false, false);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
