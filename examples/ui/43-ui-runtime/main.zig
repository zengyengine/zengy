//! Example 43: Full UiRuntime coordination (tree, router, toasts, transitions, bindings, stepWithInput).
const std = @import("std");
const ui_core = @import("ui_core");
const harness = @import("../common/ui_example_harness.zig");

pub fn run(allocator: std.mem.Allocator) !void {
    var ctx = harness.ExampleContext.init(allocator, 800, 600);
    defer ctx.deinit();

    const home = try ctx.addPanel(null, "home_screen", .{ .width = 400, .height = 240, .visible = true });
    const btn = try ctx.addButton(home, "open_btn", "Open Details", "open", .{ .width = 140, .height = 36 });
    const details = try ctx.addPanel(null, "details_screen", .{ .width = 400, .height = 240, .visible = false });

    try ctx.rt.router.push(&ctx.rt.tree, ctx.rt.tree.idOf(home).?);
    _ = try ctx.rt.toasts.push("Runtime initialized", 1.0, 0);

    try ctx.rt.transitions.start(.{
        .node = ctx.rt.tree.idOf(btn).?,
        .duration_s = 0.2,
        .from_alpha = 0.5,
        .to_alpha = 1.0,
    });

    ctx.step(0.25);
    try ctx.rt.router.push(&ctx.rt.tree, ctx.rt.tree.idOf(details).?);
    try std.testing.expect(!ctx.rt.tree.nodes.items[home].style.visible);
    try std.testing.expect(ctx.rt.tree.nodes.items[details].style.visible);

    _ = ctx.rt.router.pop(&ctx.rt.tree);
    ctx.step(1.0);
    try std.testing.expectEqual(@as(usize, 0), ctx.rt.toasts.items.items.len);

    _ = try ctx.paint();
    try ctx.assertCommandsNonEmpty();
}

pub fn main() !void {
    var gpa: std.heap.DebugAllocator(.{}) = .init;
    defer _ = gpa.deinit();
    try run(gpa.allocator());
}
