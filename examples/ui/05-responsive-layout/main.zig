//! Example 05: Responsive layout with percent sizing, 9-point anchors, viewport resize, and DPI scale.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const badge = try ctx.addPanel(null, "corner_badge", .{
        .position = .absolute,
        .anchor = .bottom_right,
        .width_spec = .{ .px = 120 },
        .height_spec = .{ .px = 40 },
    });

    ctx.step(1.0 / 60.0);
    const small_x = ctx.rt.tree.nodes.items[badge].layout.x;

    // Resize viewport and increase DPI scale; anchored node repositions cleanly.
    ctx.viewport_w = 1280;
    ctx.viewport_h = 720;
    ctx.dpi_scale = 1.5;
    ctx.step(1.0 / 60.0);

    const wide_x = ctx.rt.tree.nodes.items[badge].layout.x;
    try std.testing.expect(wide_x > small_x);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
