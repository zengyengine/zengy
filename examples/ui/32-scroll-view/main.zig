//! Example 32: Scrollable container with wheel scrolling, clipping, and scrollbar emission.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const scroll = try ctx.rt.tree.createNode(null, .{
        .id = "scroll_view",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .width = 240, .height = 120, .clip_children = true },
    });
    for (0..12) |i| {
        var id_buf: [16]u8 = undefined;
        const id = try std.fmt.bufPrint(&id_buf, "entry_{d}", .{i});
        _ = try ctx.addLabel(scroll, id, "Scrollable Entry", .{ .height = 28 });
    }

    ctx.step(1.0 / 60.0);
    _ = try ctx.stepInput(.{ .mouse_x = 40, .mouse_y = 40, .wheel_dy = -1.0 }, 1.0 / 60.0);
    try std.testing.expect(ctx.rt.tree.nodes.items[scroll].scroll_y > 0.0);

    const cmds = try ctx.paint();
    try harness.assertCommandsNonEmpty(cmds);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
