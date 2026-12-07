//! Example 34: Virtualized multi-column grid with ensureVisible scrolling.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const grid_panel = try ctx.addPanel(null, "virtual_grid", .{
        .layout_mode = .grid,
        .grid = .{ .columns = 4 },
        .width = 320,
        .height = 160,
        .gap = 4,
    });

    const scroll_y = ui_core.binding.VirtualGridWindow.ensureVisible(45, 4, 32.0, 0.0, 160.0);
    const win = ui_core.binding.VirtualGridWindow.compute(500, 4, 32.0, scroll_y, 160.0, 1);
    try std.testing.expect(45 >= win.start_index and 45 < win.end_index);

    for (win.start_index..win.end_index) |idx| {
        var buf: [20]u8 = undefined;
        const lbl = try std.fmt.bufPrint(&buf, "Cell {d}", .{idx});
        _ = try ctx.addButton(grid_panel, lbl, lbl, lbl, .{ .height = 28 });
    }

    ctx.step(1.0 / 60.0);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
