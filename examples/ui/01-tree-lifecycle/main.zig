//! Example 01: Retained UiTree lifecycle, generational handles, reparenting, and subtree removal.
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const root = try ctx.addPanel(null, "root", .{ .width = 640, .height = 400 });
    const group_a = try ctx.addPanel(root, "group_a", .{ .width = 280, .height = 180 });
    const group_b = try ctx.addPanel(root, "group_b", .{ .width = 280, .height = 180 });
    const card = try ctx.addLabel(group_a, "status_card", "Active Item", .{ .height = 32 });
    const card_id = ctx.rt.tree.idOf(card).?;

    // Reparent card from group_a to group_b and verify handle stays valid.
    try ctx.rt.tree.reparent(card, group_b);
    try std.testing.expect(ctx.rt.tree.resolveId(card_id) != null);

    ctx.step(1.0 / 60.0);
    const cmds = try ctx.paint();
    try harness.assertCommandsNonEmpty(cmds);

    // Destroy group_b subtree via UiRuntime and verify generational handle is invalidated.
    ctx.rt.destroySubtree(group_b);
    try std.testing.expect(ctx.rt.tree.resolveId(card_id) == null);
    try std.testing.expect(ctx.rt.tree.findById("group_a") != null);
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
