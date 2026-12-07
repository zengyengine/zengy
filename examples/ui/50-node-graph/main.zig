//! Example 50: Node graph with cubic Bezier wire connections via UiCanvas.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

fn renderWires(_: ?*anyopaque, rect: ui_core.Rect, out: *std.ArrayList(graphics.DrawCommand), alloc: std.mem.Allocator) anyerror!void {
    var cv = ui_core.canvas.UiCanvas.init(alloc, out);
    try cv.drawBezierCubic(
        rect.x + 90,
        rect.y + 60,
        rect.x + 170,
        rect.y + 60,
        rect.x + 180,
        rect.y + 150,
        rect.x + 260,
        rect.y + 150,
        16,
        2.5,
        .{ .r = 0.4, .g = 0.85, .b = 0.65, .a = 1.0 },
    );
}

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const graph = try ctx.rt.tree.createNode(null, .{
        .id = "node_graph",
        .kind = .panel,
        .style = .{ .width = 500, .height = 300 },
        .on_render = renderWires,
    });
    _ = try ctx.addPanel(graph, "node_a", .{ .position = .absolute, .left = 20, .top = 40, .width = 70, .height = 44 });
    _ = try ctx.addPanel(graph, "node_b", .{ .position = .absolute, .left = 260, .top = 130, .width = 70, .height = 44 });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try std.testing.expect(cmds.len > 16);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
