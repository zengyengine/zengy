//! Example 16: Vector paths via UiCanvas (drawArc, drawBezierQuadratic, drawBezierCubic, Path2D).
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
    const stroke = graphics.Color{ .r = 0.3, .g = 0.85, .b = 0.95, .a = 1.0 };

    try cv.drawArc(80, 80, 40, 0, std.math.pi * 1.25, 16, 3.0, stroke);
    try cv.drawBezierQuadratic(20, 160, 100, 100, 180, 160, 12, 2.0, stroke);
    try cv.drawBezierCubic(20, 220, 70, 170, 130, 270, 180, 220, 16, 2.0, stroke);

    var path = ui_core.canvas.Path2D.init(frame_alloc);
    try path.moveTo(220, 40);
    try path.lineTo(300, 40);
    try path.lineTo(280, 110);
    try path.close();
    try cv.fillPath(&path, .{ .r = 0.2, .g = 0.5, .b = 0.9, .a = 0.8 });

    try harness.assertCommandsNonEmpty(cmds.items);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
