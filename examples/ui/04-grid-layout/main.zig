//! Example 04: Grid layout with fixed columns, col_span, and row_span.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const grid = try ctx.addPanel(null, "dashboard_grid", .{
        .layout_mode = .grid,
        .grid = .{ .columns = 3 },
        .gap = 8,
        .padding = 10,
        .width = 340,
        .height = 260,
    });

    const banner = try ctx.addPanel(grid, "banner", .{ .col_span = 2, .height = 48 });
    const sidebar = try ctx.addPanel(grid, "sidebar", .{ .row_span = 2, .height = 104 });
    const cell_a = try ctx.addPanel(grid, "cell_a", .{ .height = 48 });
    const cell_b = try ctx.addPanel(grid, "cell_b", .{ .height = 48 });

    ctx.step(1.0 / 60.0);
    const r_banner = ctx.rt.tree.nodes.items[banner].layout;
    const r_sidebar = ctx.rt.tree.nodes.items[sidebar].layout;
    const r_a = ctx.rt.tree.nodes.items[cell_a].layout;
    const r_b = ctx.rt.tree.nodes.items[cell_b].layout;

    try std.testing.expect(r_banner.width > r_a.width);
    try std.testing.expect(r_sidebar.x > r_banner.x);
    try std.testing.expect(r_b.y > r_banner.y);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
