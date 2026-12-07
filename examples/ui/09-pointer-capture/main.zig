//! Example 09: Pointer capture retaining pointer events while dragging outside node bounds.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const track = try ctx.addPanel(null, "slider_track", .{ .width = 200, .height = 36 });
    const thumb = try ctx.addButton(track, "slider_thumb", "Drag", "drag", .{ .width = 32, .height = 28 });

    ctx.step(1.0 / 60.0);
    const r = ctx.rt.tree.nodes.items[thumb].layout;

    // Press inside thumb to establish pointer capture, then move far outside bounds.
    _ = ctx.rt.tree.updatePointer(r.x + 8, r.y + 8, true, true, false);
    try std.testing.expectEqual(@as(?usize, thumb), ctx.rt.tree.pointer_capture_node);

    const active = ctx.rt.tree.updatePointer(580, 400, true, false, false);
    try std.testing.expectEqual(@as(?usize, thumb), active);

    // Releasing pointer clears capture.
    _ = ctx.rt.tree.updatePointer(580, 400, false, false, true);
    try std.testing.expect(ctx.rt.tree.pointer_capture_node == null);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
