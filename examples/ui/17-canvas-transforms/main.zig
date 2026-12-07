//! Example 17: Hierarchical 2D canvas state stack (save/restore, translate, rotate, scale, clip).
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

    try cv.save();
    cv.translate(100, 80);
    cv.rotate(std.math.pi * 0.25);
    cv.scale(1.5, 1.5);
    cv.setOpacity(0.75);
    try cv.pushClip(-40, -40, 80, 80);
    try cv.fillRect(-20, -10, 40, 20, .{ .r = 0.9, .g = 0.5, .b = 0.2, .a = 1.0 });
    try cv.restore();

    // State stack and clip depth are cleanly restored.
    try std.testing.expectEqual(@as(usize, 0), cv.state.clip_depth);
    try std.testing.expectApproxEqAbs(@as(f32, 1.0), cv.state.opacity, 1e-6);
    try harness.assertCommandsNonEmpty(cmds.items);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
