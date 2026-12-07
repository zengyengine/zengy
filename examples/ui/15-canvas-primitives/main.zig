//! Example 15: UiCanvas 2D primitives (fillRect, strokeRect, fillCircle, drawLine, fillTriangle, fillPolygon).
const std = @import("std");
const graphics = @import("graphics");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var arena = std.heap.ArenaAllocator.init(allocator);
    defer arena.deinit();
    const frame_alloc = arena.allocator();

    var cmds: std.ArrayList(graphics.DrawCommand) = .empty;
    var cv = ui_core.canvas.UiCanvas.init(frame_alloc, &cmds);

    try cv.fillRect(10, 10, 80, 40, .{ .r = 0.2, .g = 0.4, .b = 0.8, .a = 1.0 });
    try cv.strokeRect(10, 10, 80, 40, 2.0, .{ .r = 0.9, .g = 0.9, .b = 1.0, .a = 1.0 });
    try cv.drawCircle(140, 30, 18, 16, .{ .r = 0.2, .g = 0.8, .b = 0.5, .a = 1.0 });
    try cv.drawLine(10, 70, 180, 90, 2.0, .{ .r = 1.0, .g = 0.7, .b = 0.2, .a = 1.0 });
    try cv.fillTriangle(200, 10, 240, 50, 180, 50, .{ .r = 0.9, .g = 0.3, .b = 0.4, .a = 1.0 });

    const poly = [_][2]f32{ .{ 260, 10 }, .{ 300, 10 }, .{ 310, 40 }, .{ 270, 50 }, .{ 250, 30 } };
    try cv.fillPolygon(&poly, .{ .r = 0.7, .g = 0.5, .b = 0.9, .a = 1.0 });

    try harness.assertCommandsNonEmpty(cmds.items);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
