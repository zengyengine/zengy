//! Example 10: Tab focus navigation, directional navigation, and modal FocusStack trapping.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const row = try ctx.addPanel(null, "nav_row", .{ .direction = .row, .width = 320, .height = 60 });
    const b1 = try ctx.addButton(row, "b1", "First", "first", .{ .width = 100, .height = 36 });
    const b2 = try ctx.addButton(row, "b2", "Second", "second", .{ .width = 100, .height = 36 });

    const modal = try ctx.addPanel(null, "confirm_modal", .{ .layer = .modal, .visible = false, .width = 220, .height = 120 });
    const modal_ok = try ctx.addButton(modal, "modal_ok", "Confirm", "confirm", .{ .width = 90, .height = 32 });

    ctx.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(?usize, b2), ui_core.focus.navigateDirectional(&ctx.rt.tree, b1, .right));

    var stack: ui_core.focus.FocusStack = .{};
    defer stack.deinit(allocator);
    try stack.pushModal(allocator, ctx.rt.tree.idOf(modal).?, ctx.rt.tree.idOf(b2).?);
    ctx.rt.tree.nodes.items[modal].style.visible = true;

    ctx.step(1.0 / 60.0);
    try std.testing.expectEqual(@as(?usize, modal_ok), ui_core.focus.navigateDirectional(&ctx.rt.tree, null, .down));

    const restored = stack.popModal().?;
    try std.testing.expectEqual(@as(?usize, b2), ctx.rt.tree.resolveId(restored));

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
