//! Example 02: DirtyFlags layout/paint invalidation and scroll preservation across updates.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 640, 480);
    defer ctx.deinit();

    const scroller = try ctx.rt.tree.createNode(null, .{
        .id = "log_scroll",
        .kind = .panel,
        .scrollable = true,
        .style = .{ .width = 320, .height = 140, .padding = 8 },
    });
    const header = try ctx.addLabel(scroller, "header", "Initial Status", .{ .height = 24 });
    for (0..8) |i| {
        var buf: [24]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "row_{d}", .{i});
        _ = try ctx.addLabel(scroller, id, "Log entry line", .{ .height = 28 });
    }

    ctx.step(1.0 / 60.0);
    ctx.rt.tree.scrollNode(scroller, 40.0);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), ctx.rt.tree.nodes.items[scroller].scroll_y, 1e-4);

    // Updating text marks layout/paint dirty while preserving scroll offset.
    try ctx.rt.tree.setText(header, "Updated Status");
    try std.testing.expect(ctx.rt.tree.dirty.layout or ctx.rt.tree.dirty.paint);

    ctx.step(1.0 / 60.0);
    try std.testing.expectApproxEqAbs(@as(f32, 40.0), ctx.rt.tree.nodes.items[scroller].scroll_y, 1e-4);
    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
