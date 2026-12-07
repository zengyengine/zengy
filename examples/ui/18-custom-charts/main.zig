//! Example 18: Custom data visualization chart rendered via on_render + UiCanvas.
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

const ChartData = struct {
    values: []const f32,
};

fn renderBarChart(
    raw_ctx: ?*anyopaque,
    rect: ui_core.Rect,
    out_cmds: *std.ArrayList(graphics.DrawCommand),
    allocator: std.mem.Allocator,
) anyerror!void {
    const data: *const ChartData = @ptrCast(@alignCast(raw_ctx.?));
    var cv = ui_core.canvas.UiCanvas.init(allocator, out_cmds);
    const count: f32 = @floatFromInt(data.values.len);
    const bar_w = (rect.width - 16.0) / count;
    for (data.values, 0..) |v, i| {
        const fi: f32 = @floatFromInt(i);
        const h = (rect.height - 16.0) * @min(1.0, v);
        try cv.fillRect(
            rect.x + 8.0 + fi * bar_w + 2.0,
            rect.y + rect.height - 8.0 - h,
            bar_w - 4.0,
            h,
            .{ .r = 0.25, .g = 0.68, .b = 0.92, .a = 1.0 },
        );
    }
}

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    var data = ChartData{ .values = &.{ 0.35, 0.80, 0.55, 0.95, 0.45 } };
    _ = try ctx.rt.tree.createNode(null, .{
        .id = "throughput_chart",
        .kind = .custom,
        .style = .{ .width = 320, .height = 180 },
        .on_render = renderBarChart,
        .on_render_ctx = &data,
    });

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try std.testing.expect(cmds.len >= 5);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
