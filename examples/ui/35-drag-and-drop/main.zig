//! Example 35: Drag-and-drop state machine with threshold tracking and target validation.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const src = try ctx.addButton(null, "drag_src", "Item", "drag", .{ .width = 80, .height = 40 });
    const dst = try ctx.addPanel(null, "drop_dst", .{ .width = 120, .height = 80 });
    const src_id = ctx.rt.tree.idOf(src).?;
    const dst_id = ctx.rt.tree.idOf(dst).?;

    ctx.rt.drag_drop.beginDrag(src_id, .{ .item_id = 42, .kind = 1 }, 20, 20);
    ctx.rt.drag_drop.updateDrag(22, 21, null);
    try std.testing.expect(!ctx.rt.drag_drop.threshold_met);

    ctx.rt.drag_drop.updateDrag(60, 40, dst_id);
    try std.testing.expect(ctx.rt.drag_drop.threshold_met);
    ctx.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(?ui_core.UiNodeId, dst_id), ctx.rt.drag_drop.hover_target);

    ctx.rt.drag_drop.cancelDrag();
    try std.testing.expect(!ctx.rt.drag_drop.active);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
