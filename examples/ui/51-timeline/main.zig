//! Example 51: Timeline scrubber with ruler ticks, tracks, and keyframe markers via UiCanvas.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

fn renderTimeline(_: ?*anyopaque, rect: ui_core.Rect, out: *std.ArrayList(graphics.DrawCommand), alloc: std.mem.Allocator) anyerror!void {
    var cv = ui_core.canvas.UiCanvas.init(alloc, out);
    var i: usize = 0;
    while (i <= 10) : (i += 1) {
        const x = rect.x + 12.0 + @as(f32, @floatFromInt(i)) * 40.0;
        try cv.drawLine(x, rect.y + 4, x, rect.y + 18, 1.0, .{ .r = 0.6, .g = 0.65, .b = 0.72, .a = 1.0 });
    }
    try cv.drawCircle(rect.x + 92, rect.y + 44, 5, 8, .{ .r = 0.95, .g = 0.75, .b = 0.2, .a = 1.0 });
    try cv.drawCircle(rect.x + 212, rect.y + 44, 5, 8, .{ .r = 0.95, .g = 0.75, .b = 0.2, .a = 1.0 });
}

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    _ = try ctx.rt.tree.createNode(null, .{
        .id = "timeline_editor",
        .kind = .custom,
        .style = .{ .width = 460, .height = 120 },
        .on_render = renderTimeline,
    });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try std.testing.expect(cmds.len >= 12);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
