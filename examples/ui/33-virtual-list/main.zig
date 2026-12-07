//! Example 33: Virtualized list windowing 10,000 items with bounded visible UI nodes.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const list_panel = try ctx.addPanel(null, "virtual_list", .{ .width = 280, .height = 200 });
    const win = ui_core.binding.VirtualGridWindow.compute(10_000, 1, 24.0, 240.0, 200.0, 1);
    try std.testing.expect(win.end_index > win.start_index);
    try std.testing.expect(win.end_index - win.start_index <= 16);

    for (win.start_index..win.end_index) |idx| {
        var buf: [24]u8 = undefined;
        const lbl = try std.fmt.bufPrint(&buf, "Row #{d}", .{idx});
        _ = try ctx.addLabel(list_panel, lbl, lbl, .{ .height = 24 });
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
